import Foundation
import Testing
import SwiftModel

/// A clock with its own time type, written without SwiftModel: it stores each sleeping task's
/// hash value. The conformance below is all that knows about SwiftModel.
private final class DateClock: @unchecked Sendable {
    struct Sleep {
        let id: UUID
        let deadline: Date
        let taskHash: Int?
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var _now = Date(timeIntervalSinceReferenceDate: 0)
    private var _sleeps: [Sleep] = []

    var now: Date { lock.withLock { _now } }
    var sleeps: [Sleep] { lock.withLock { _sleeps } }

    func sleep(for seconds: TimeInterval) async throws {
        let id = UUID()
        let taskHash = withUnsafeCurrentTask { $0?.hashValue }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = lock.withLock {
                    if Task.isCancelled { return true }
                    _sleeps.append(Sleep(id: id, deadline: _now + seconds, taskHash: taskHash, continuation: continuation))
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let sleep = lock.withLock { _sleeps.firstIndex { $0.id == id }.map { _sleeps.remove(at: $0) } }
            sleep?.continuation.resume(throwing: CancellationError())
        }
    }

    func wakeFirst(through limit: Date) -> Sleep? {
        let sleep: Sleep? = lock.withLock {
            guard let first = _sleeps.min(by: { $0.deadline < $1.deadline }), first.deadline <= limit else {
                _now = max(_now, limit)
                return nil
            }
            _sleeps.removeAll { $0.id == first.id }
            _now = max(_now, first.deadline)
            return first
        }
        sleep?.continuation.resume()
        return sleep
    }
}

extension DateClock: SteppableTestClock {
    var nextDeadline: Date? { sleeps.map(\.deadline).min() }
    func wakeNext(through limit: Date) -> TestClockSleeper? {
        wakeFirst(through: limit).map { TestClockSleeper(taskHash: $0.taskHash) }
    }
    func isSleeping(_ sleeper: TestClockSleeper) -> Bool {
        sleeps.contains { TestClockSleeper(taskHash: $0.taskHash) == sleeper }
    }
}

@Model private struct DateTickModel {
    let clock: DateClock
    let onMainActor: Bool
    var ticks: [TimeInterval] = []

    func onActivate() {
        if onMainActor {
            node.task { @MainActor in try await tick() } catch: { _ in }
        } else {
            node.task { try await tick() } catch: { _ in }
        }
    }

    private func tick() async throws {
        while true {
            try await clock.sleep(for: 1)
            await Task.yield()
            ticks.append(clock.now.timeIntervalSinceReferenceDate)
        }
    }
}

@Suite(.modelTesting)
struct CustomTestClockTests {
    @Test(arguments: [false, true])
    func aClockThatStoresOnlyTheTaskHashSteps(onMainActor: Bool) async {
        let clock = DateClock()
        let model = DateTickModel(clock: clock, onMainActor: onMainActor).withAnchor()
        await clock.advance(to: clock.now + 5)
        await expect(model.ticks == [1, 2, 3, 4, 5])
    }

    @Test func aDateClockAdvancesByAnInterval() async {
        let clock = DateClock()
        let model = DateTickModel(clock: clock, onMainActor: false).withAnchor()
        await clock.advance(by: 2)
        await expect(model.ticks == [1, 2])
        await clock.advance(by: 1.5)
        await expect(model.ticks == [1, 2, 3])
        #expect(clock.now == Date(timeIntervalSinceReferenceDate: 3.5))
    }

    /// `advance` compares sleepers, so both ways of making one must agree within a task.
    @Test func bothWaysToMakeASleeperAgree() async {
        #expect(TestClockSleeper(taskHash: withUnsafeCurrentTask { $0?.hashValue }) == .current)
        let other = await Task { TestClockSleeper.current }.value
        #expect(other != .current)
    }
}
