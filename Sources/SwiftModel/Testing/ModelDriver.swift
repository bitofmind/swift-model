import Foundation
import ConcurrencyExtras

enum _ModelDriverLocals {
    /// Set while a `ModelDriver` anchors its model, and kept by the model's contexts.
    @TaskLocal static var executorBox: (any Sendable)? = nil
}

#if canImport(Dispatch)
/// EXPERIMENT: drives a live model, outside any test, on a clock that stands still. Moves to
/// the next sleep, waits until the model has finished what that started, and stops there.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
@_spi(ModelDriver) public final class ModelDriver<C: SteppableTestClock>: @unchecked Sendable {
    public let clock: C
    private let executor: _DrainTestExecutor
    private let box: any Sendable
    private let context = LockIsolated<AnyContext?>(nil)
    /// Work the driver can't see (a request, a video loading), by name.
    private let external = LockIsolated<(count: Int, lastChangeNs: UInt64)>((0, 0))

    public init(clock: C) {
        self.clock = clock
        box = _makeTestExecutorBox()!
        executor = box as! _DrainTestExecutor
        var queue = BackgroundCallQueue()
        queue.testExecutorBox = box
        _driverBackgroundCallQueue.setValue(queue)
    }

    deinit {
        executor.retire()
        _driverBackgroundCallQueue.setValue(nil)
    }

    public func anchor<M: Model>(_ make: () -> M) -> M {
        let model = _ModelDriverLocals.$executorBox.withValue(box) { _TestExecutorBox.$current.withValue(box) { make() } }
        context.setValue(model.context)
        return model
    }

    /// Runs `operation` as work the model is waiting for.
    public func busy<T>(_ operation: () async throws -> T) async rethrows -> T {
        external.withValue { $0 = ($0.count + 1, _drainMonotonicNs()) }
        defer { external.withValue { $0 = ($0.count - 1, _drainMonotonicNs()) } }
        return try await operation()
    }

    /// `request`, reported as busy while it runs. For a service outside the automation: one that
    /// itself sleeps on the stopped clock would never answer. Count its messages instead.
    public func tracked<each A, R>(_ request: @escaping @Sendable (repeat each A) async throws -> R) -> @Sendable (repeat each A) async throws -> R {
        { (args: repeat each A) in try await self.busy { try await request(repeat each args) } }
    }

    /// Messages to and from other driven processes. Call `messageSent` before one leaves, and
    /// `messageReceived` once it has been handed to the model. While the processes' sums
    /// differ, a message is on its way.
    private let messages = LockIsolated<(sent: Int, received: Int)>((0, 0))
    public func messageSent() { messages.withValue { $0.sent += 1 } }
    public func messageReceived() { messages.withValue { $0.received += 1 } }

    public struct Status: Equatable, Sendable {
        public var isIdle: Bool
        public var sent: Int
        public var received: Int
        public var lastActivityNs: UInt64
    }
    public var status: Status {
        let m = messages.value
        return Status(isIdle: context.value.map(isIdle) ?? true, sent: m.sent, received: m.received, lastActivityNs: lastActivityNs)
    }

    /// Moves to the next sleep, no later than `limit`, and waits. `false` when none was due.
    @discardableResult
    public func step(through limit: C.Instant) async -> Bool {
        await quiet()
        guard let next = clock.nextDeadline, next <= limit, let woken = clock.wakeNext(through: limit) else { return false }
        await quiet(orUntil: { self.clock.isSleeping(woken) })
        return true
    }

    public func advance(to deadline: C.Instant) async {
        while await step(through: deadline) {}
        _ = clock.wakeNext(through: deadline)
    }

    /// Steps until `condition` is true, and stops at that moment. `false` if `limit` came first.
    public func advance(to limit: C.Instant, until condition: @Sendable () -> Bool) async -> Bool {
        await quiet()
        while !condition() {
            guard await step(through: limit) else {
                _ = clock.wakeNext(through: limit)
                return condition()
            }
            // `step` may have returned as soon as its sleeper slept again.
            await quiet()
        }
        return true
    }

    /// Waits until nothing of the model runs or is queued. `isDone` skips the last wait, which
    /// proves silence, once the model is idle.
    public func quiet(orUntil isDone: () -> Bool = { false }) async {
        if ProcessInfo.processInfo.environment["DRIVER_NO_WAIT"] != nil { for _ in 0..<20 { await Task.yield() }; return }   // control
        guard let context = context.value else { return }
        var rounds = 0
        while !Task.isCancelled {
            await executor.waitUntilIdleOrDeadline(_drainMonotonicNs() &+ 1_000_000_000)
            let deadline = _drainMonotonicNs() &+ 1_000_000_000
            if !backgroundCall.isIdle { await backgroundCall.waitForCurrentItems(deadline: deadline) }
            if !context.mainCallQueue.isIdle { await context.mainCallQueue.waitForCurrentItems(deadline: deadline) }
            guard isIdle(context) else { try? await Task.sleep(for: .milliseconds(1)); continue }
            if isDone() { return }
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

    private var lastActivityNs: UInt64 { max(executor.activityNs, external.value.lastChangeNs) }
    private func isIdle(_ context: AnyContext) -> Bool {
        executor.isExecutorIdle && external.value.count == 0 && backgroundCall.isIdle
            && context.mainCallQueue.isIdle && !context.hasPendingStartTask
    }
}

@Model struct _NoModel {}
#endif
