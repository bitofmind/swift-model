import Foundation
import ConcurrencyExtras

enum _ModelDriverLocals {
    /// Set while a `ModelDriver` anchors its model, and kept by the model's contexts.
    @TaskLocal static var executorBox: (any Sendable)? = nil
}

#if canImport(Dispatch)
/// A test clock a `ModelDriver` can keep together with the clocks of other processes.
@available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
@_spi(ModelDriver) public protocol DrivableClock<Instant>: SteppableTestClock where Instant: InstantProtocol, Instant.Duration == Duration {
    var now: Instant { get }
    /// Moves the time without waking anyone, also a sleeper that is due.
    func moveTime(to instant: Instant)
}
@available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
@_spi(ModelDriver) extension ModelTestClock: DrivableClock {}

/// EXPERIMENT: makes a live model, outside any test, run step by step on a clock that stands
/// still. A `DrivenGroup` does the stepping, for one process or several.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
@_spi(ModelDriver) public final class ModelDriver<C: DrivableClock>: DrivenProcess, @unchecked Sendable {
    public let clock: C
    private let start: C.Instant
    private let executor: _DrainTestExecutor
    private let box: any Sendable
    private var queue: BackgroundCallQueue
    private let context = LockIsolated<AnyContext?>(nil)
    private struct State {
        var busy: [String: Int] = [:]
        var links: [Int: Link] = [:]
        var lastChangeNs: UInt64 = 0
    }
    fileprivate struct Link {
        var name: String, sent = 0, received = 0, isClosed = false
        var held: [@Sendable () -> Void] = []
    }
    private let state = LockIsolated(State())

    public init(clock: C) {
        self.clock = clock
        start = clock.now
        box = _makeTestExecutorBox()!
        executor = box as! _DrainTestExecutor
        queue = BackgroundCallQueue()
        queue.testExecutorBox = box
        executor.driverQueue.setValue(queue)
    }

    deinit {
        executor.retire()
        executor.driverQueue.setValue(nil)   // they refer to each other
    }

    public func anchor<M: Model>(_ make: () -> M) -> M {
        let model = _ModelDriverLocals.$executorBox.withValue(box) { _TestExecutorBox.$current.withValue(box) { make() } }
        context.setValue(model.context)
        return model
    }

    // MARK: Work the driver can't see

    /// Runs `operation`, which takes real time, as work the model is waiting for.
    public func busy<T>(_ name: String = "work", _ operation: () async throws -> T) async rethrows -> T {
        change { $0.busy[name, default: 0] += 1 }
        defer { change { $0.busy[name]! -= 1; if $0.busy[name] == 0 { $0.busy[name] = nil } } }
        return try await operation()
    }

    /// `request`, reported as busy while it runs. For a service outside the group: one that
    /// itself sleeps on the stopped clock would never answer. Use a `link` for that.
    public func tracked<each A, R>(_ name: String = "request", _ request: @escaping @Sendable (repeat each A) async throws -> R) -> @Sendable (repeat each A) async throws -> R {
        { (args: repeat each A) in try await self.busy(name) { try await request(repeat each args) } }
    }

    /// This end of a connection to another process in the group. Both ends use the same name,
    /// and a new connection needs a new name. Make it before connecting.
    public func link(_ name: String) -> DriverLink {
        let id = change { state in
            let id = state.links.count
            state.links[id] = Link(name: name)
            return id
        }
        return DriverLink { [weak self] action in
            self?.change { state in
                switch action {
                case .sent:
                    state.links[id]!.sent += 1
                case let .received(handle):
                    state.links[id]!.received += 1
                    // After `close()` nobody listens, whether or not it had arrived by then.
                    if !state.links[id]!.isClosed { state.links[id]!.held.append(handle) }
                case let .closedByPeer(handle):
                    if state.links[id]!.isClosed { return }
                    state.links[id]!.isClosed = true
                    state.links[id]!.held.append(handle)
                case .close:
                    state.links[id]!.isClosed = true
                    state.links[id]!.held = []
                }
            }
        }
    }

    @discardableResult
    private func change<T>(_ body: @Sendable (inout State) -> T) -> T where T: Sendable {
        state.withValue { $0.lastChangeNs = _drainMonotonicNs(); return body(&$0) }
    }

    // MARK: Stepping, for a process on its own

    private var alone: DrivenGroup { DrivenGroup([self]) }
    public func settle() async throws { try await alone.settle() }
    @discardableResult public func step(through limit: C.Instant) async throws -> Bool {
        try await alone.step(through: start.duration(to: limit))
    }
    public func advance(to time: C.Instant) async throws { try await alone.advance(to: start.duration(to: time)) }
    public func advance(to limit: C.Instant, until condition: @Sendable () async throws -> Bool) async throws -> Bool {
        try await alone.advance(to: start.duration(to: limit), until: condition)
    }

    // MARK: Commands

    /// Carries out a command from the group. In another process, send it there and call this.
    public func perform(_ command: DriverCommand) async -> DriverStatus {
        switch command {
        case .status: break
        case .quiet: await waitForQuiet(givingUpAfterNs: 250_000_000)
        case let .deliver(id):
            let handle = change { $0.links[id]!.held.isEmpty ? nil : $0.links[id]!.held.removeFirst() }
            handle?()
        case let .wake(time):
            let instant = start.advanced(by: time)
            clock.moveTime(to: instant)
            _ = clock.wakeNext(through: instant)
        }
        let state = state.value
        return DriverStatus(
            isIdle: context.value.map(isIdle) ?? true,
            busy: state.busy.keys.sorted(),
            links: state.links.sorted { ($0.value.name, $0.key) < ($1.value.name, $1.key) }.map {
                .init(id: $0.key, name: $0.value.name, sent: $0.value.sent, received: $0.value.received, isClosed: $0.value.isClosed, held: $0.value.held.count)
            },
            nextSleep: clock.nextDeadline.map { start.duration(to: $0) },
            lastActivityNs: lastActivityNs)
    }

    /// Waits until nothing of the model runs or is queued, and nothing has for a while. Gives
    /// up when it isn't idle by then, so that the group can say what it waits for.
    private func waitForQuiet(givingUpAfterNs limit: UInt64) async {
        guard let context = context.value else { return }
        let giveUpNs = _drainMonotonicNs() &+ limit
        var rounds = 0
        while !Task.isCancelled {
            await executor.waitUntilIdleOrDeadline(giveUpNs)
            if !queue.isIdle { await queue.waitForCurrentItems(deadline: giveUpNs) }
            if !context.mainCallQueue.isIdle { await context.mainCallQueue.waitForCurrentItems(deadline: giveUpNs) }
            guard isIdle(context) else {
                if _drainMonotonicNs() >= giveUpNs { return }
                try? await Task.sleep(for: .milliseconds(1))
                continue
            }
            let last = lastActivityNs
            let silence = _drainMonotonicNs() &- last
            // First a few trips through the main queue, whose jobs aren't counted.
            await TestAccess<_NoModel>._passThroughMainQueue()
            guard isIdle(context), lastActivityNs == last else { rounds = 0; continue }
            rounds += 1
            if rounds < 20 { continue }
            if silence >= 30_000_000 { return }
            try? await Task.sleep(for: .nanoseconds(Int64(30_000_000 - silence)))
        }
    }

    private var lastActivityNs: UInt64 { max(executor.activityNs, state.value.lastChangeNs) }
    private func isIdle(_ context: AnyContext) -> Bool {
        executor.isExecutorIdle && state.value.busy.isEmpty && queue.isIdle
            && context.mainCallQueue.isIdle && !context.hasPendingStartTask
    }
}

/// One end of a connection between two driven processes.
@_spi(ModelDriver) public struct DriverLink: Sendable {
    enum Action { case sent, received(@Sendable () -> Void), closedByPeer(@Sendable () -> Void), close }
    let perform: @Sendable (Action) -> Void
    /// Call it before a message leaves.
    public func sent() { perform(.sent) }
    /// Call it when a message arrives. `handle` gives it to the model, when it is its turn.
    public func received(_ handle: @escaping @Sendable () -> Void) { perform(.received(handle)) }
    /// Call it when the other end has closed the connection. `handle` comes after the messages before it.
    public func closedByPeer(_ handle: @escaping @Sendable () -> Void = {}) { perform(.closedByPeer(handle)) }
    /// Call it when this end closes the connection, or fails to connect. Messages not yet handled are dropped.
    public func close() { perform(.close) }
}

@Model struct _NoModel {}
#endif
