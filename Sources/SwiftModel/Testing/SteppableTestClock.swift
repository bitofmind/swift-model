import Foundation

/// A test clock whose time SwiftModel moves, one sleeper at a time, waiting for the model to
/// finish its work in between.
///
/// `ModelTestClock` is the ready-made one. Conform your own clock type to give it the same
/// `advance(by:)` and `advance(to:)`. The clock only keeps the time and its sleepers; it needs
/// no knowledge of models. Advancing finds the model through the running `.modelTesting` test.
public protocol SteppableTestClock<Instant>: Sendable {
    associatedtype Instant: Comparable & Sendable

    /// The current time.
    var now: Instant { get }

    /// The earliest deadline anything is sleeping until, or `nil` when nothing sleeps.
    var nextDeadline: Instant? { get }

    /// Moves the time to the earliest deadline, if it is no later than `limit`, and wakes the
    /// one sleeper that has waited longest for it. When nothing is due, moves the time to
    /// `limit` and returns `nil`.
    func wakeNext(through limit: Instant) -> TestClockSleeper?

    /// Whether the task is asleep on this clock now.
    func isSleeping(_ sleeper: TestClockSleeper) -> Bool
}

/// The task behind a sleep on a `SteppableTestClock`. Read `current` inside the clock's sleep.
///
/// A clock in a module that doesn't import SwiftModel can store the task's hash value instead,
/// and its conformance, in a test-support module, make the sleeper from it:
///
/// ```swift
/// // In the clock's sleep:
/// let taskHash = withUnsafeCurrentTask { $0?.hashValue }
/// // In the conformance:
/// TestClockSleeper(taskHash: taskHash)
/// ```
public struct TestClockSleeper: Hashable, Sendable {
    private let taskHash: Int?

    /// - Parameter taskHash: `withUnsafeCurrentTask { $0?.hashValue }`, read inside the clock's sleep.
    public init(taskHash: Int?) {
        self.taskHash = taskHash
    }

    public static var current: TestClockSleeper {
        TestClockSleeper(taskHash: withUnsafeCurrentTask { $0?.hashValue })
    }
}

extension SteppableTestClock {
    /// Moves the time to `deadline`, waking each sleeper at its own deadline and letting the
    /// model finish what that starts before the next one wakes. A one-second timer advanced
    /// by three seconds ticks at 1, 2 and 3.
    ///
    /// It returns once the model is quiet, so no `settle()` is needed around it. Unlike
    /// `settle()` it leaves exhaustivity tracking alone.
    public func advance(to deadline: Instant) async {
        let endWait = _TestWaitLog.begin("a test clock's advance")
        defer { endWait() }
        // Work started before the call: a task must reach its sleep before time moves.
        guard await _waitForModel(.quiet) else { return }
        while !Task.isCancelled {
            if let next = nextDeadline, next <= deadline {
                guard let woken = wakeNext(through: deadline) else { continue }
                guard await _waitForModel(.idle) else { return }
                // Idle, and the woken task sleeps again: this step is done. If it doesn't, it
                // has ended, or it is on the main actor, whose work the harness can't count.
                if !isSleeping(woken) {
                    guard await _waitForModel(.quiet, orUntil: { isSleeping(woken) }) else { return }
                }
            } else {
                // Nothing due. What the last step started may still be on its way to a sleep.
                guard await _waitForModel(.quiet) else { return }
                if let next = nextDeadline, next <= deadline { continue }
                _ = wakeNext(through: deadline)
                return
            }
        }
    }

    /// False when the wait was given up (cancelled, or a runaway that was reported).
    private func _waitForModel(_ wait: _ModelWait, orUntil isDone: @Sendable () -> Bool = { false }) async -> Bool {
        if let result = await _ModelTestingLocals.scope?.waitForModel(wait, orUntil: isDone) { return result }
        // No model test, or a runtime without the test executor: all that is left is to let
        // other tasks run, as other test clocks do. Not at `.background`: the system can hold
        // that priority back for a second at a time when the machine is busy.
        for _ in 0..<20 { await Task<Void, Never>.detached(priority: .utility) { await Task.yield() }.value }
        return !Task.isCancelled
    }
}

package enum _ModelWait: Sendable {
    /// Nothing counted is running or queued.
    case idle
    /// Idle, nothing left on the main queue either, and no activity of any kind for
    /// `settle`'s grace.
    case quiet
}

@available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
extension SteppableTestClock where Instant: InstantProtocol {
    /// Moves the time forward by `duration`. See `advance(to:)`.
    public func advance(by duration: Instant.Duration) async {
        await advance(to: now.advanced(by: duration))
    }
}

extension SteppableTestClock where Instant == Date {
    /// Moves the time forward by `interval` seconds. See `advance(to:)`.
    public func advance(by interval: TimeInterval) async {
        await advance(to: now.addingTimeInterval(interval))
    }
}

/// A test clock for model tests. Time stands still until the test advances it.
///
/// ```swift
/// let clock = ModelTestClock()
/// let model = TimerModel().withAnchor { $0.continuousClock = clock }
/// await clock.advance(by: .seconds(3))
/// await expect(model.secondsElapsed == 3)
/// ```
@available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
public final class ModelTestClock: Clock, SteppableTestClock, @unchecked Sendable {
    public struct Instant: InstantProtocol {
        /// Time since the clock was created.
        public var offset: Swift.Duration

        public init(offset: Swift.Duration = .zero) { self.offset = offset }
        public func advanced(by duration: Swift.Duration) -> Instant { Instant(offset: offset + duration) }
        public func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        public static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleep {
        let id: UInt64
        let deadline: Instant
        let sleeper: TestClockSleeper
        let continuation: CheckedContinuation<Void, any Error>
    }

    // `@unchecked Sendable`: everything below is under `lock`, and no continuation is resumed
    // while it is held.
    private let lock = NSLock()
    private var _now = Instant()
    private var nextID: UInt64 = 0
    /// In the order they fell asleep.
    private var sleeps: [Sleep] = []

    public init() {}

    public var now: Instant { lock.withLock { _now } }
    public var minimumResolution: Swift.Duration { .zero }
    public var nextDeadline: Instant? { lock.withLock { sleeps.map(\.deadline).min() } }

    public func isSleeping(_ sleeper: TestClockSleeper) -> Bool {
        lock.withLock { sleeps.contains { $0.sleeper == sleeper } }
    }

    public func sleep(until deadline: Instant, tolerance: Swift.Duration? = nil) async throws {
        let id = lock.withLock { nextID += 1; return nextID }
        let sleeper = TestClockSleeper.current
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<Void, any Error>? = lock.withLock {
                    // Checked under the lock: a cancellation from here on finds the sleep.
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if deadline <= _now { return .success(()) }
                    sleeps.append(Sleep(id: id, deadline: deadline, sleeper: sleeper, continuation: continuation))
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let sleep = lock.withLock { sleeps.firstIndex { $0.id == id }.map { sleeps.remove(at: $0) } }
            sleep?.continuation.resume(throwing: CancellationError())
        }
    }

    public func wakeNext(through limit: Instant) -> TestClockSleeper? {
        let sleep: Sleep? = lock.withLock {
            guard let deadline = sleeps.map(\.deadline).min(), deadline <= limit,
                  let index = sleeps.firstIndex(where: { $0.deadline == deadline }) else {
                _now = max(_now, limit)
                return nil
            }
            _now = max(_now, deadline)
            return sleeps.remove(at: index)
        }
        sleep?.continuation.resume()
        return sleep?.sleeper
    }

    /// EXPERIMENT: moves the time without waking anyone, also a sleeper that is due.
    @_spi(ModelDriver) public func moveTime(to instant: Instant) { lock.withLock { _now = max(_now, instant) } }
}
