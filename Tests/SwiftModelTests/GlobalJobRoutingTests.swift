import Testing
import Foundation
import Clocks
import AsyncAlgorithms
import ConcurrencyExtras
@testable import SwiftModel

// A plain `Task {}` has no task-executor preference, so its jobs run on the global
// executor, where the drive used to be blind to them. Third-party operators such as
// AsyncAlgorithms' `combineLatest` start such a task internally. `GlobalJobRouting`
// hands global jobs enqueued by a `.modelTesting` test to that test's drain executor,
// so `settle()` waits for them.
//
// Each test makes the off-executor step deliberately slow (a blocking delay, standing
// in for a loaded CI runner) so that, without the routing, `settle()` returns before
// the step has run and the test fails deterministically
// (`SWIFT_MODEL_ROUTE_GLOBAL_JOBS=0` turns the routing off).

/// Blocks for this long, once armed, each time `SlowHop` hands on an element.
private let hopDelay = LockIsolated<Double>(0)

/// Pass-through sequence that blocks after each upstream element while `hopDelay` is
/// set. Inside `combineLatest` its `next()` runs on combineLatest's own `Task`.
private struct SlowHop<Base: AsyncSequence & Sendable>: AsyncSequence, Sendable where Base.Element: Sendable {
    typealias Element = Base.Element
    let base: Base

    struct AsyncIterator: AsyncIteratorProtocol {
        var base: Base.AsyncIterator
        mutating func next() async throws -> Element? {
            let element = try await base.next()
            let delay = hopDelay.value
            if delay > 0 { usleep(UInt32(delay * 1_000_000)) }
            return element
        }
    }

    func makeAsyncIterator() -> AsyncIterator { AsyncIterator(base: base.makeAsyncIterator()) }
}

@Model private struct DebouncedCommitModel {
    var a = 0
    var b = 0
    var committed = 0

    func onActivate() {
        node.forEach(combineLatest(SlowHop(base: Observed { a }), Observed { b }), cancelPrevious: true) { _, _ in
            guard (try? await node.continuousClock.sleep(for: .milliseconds(250))) != nil else { return }
            committed += 1
        }
    }
}

@Model private struct PlainTaskModel {
    var value = 0

    func startWork() {
        Task {
            usleep(300_000)
            value = 1
        }
    }
}

@Suite(.modelTesting(exhaustivity: .off), .serialized)
struct GlobalJobRoutingTests {
    /// An editor debounce seen downstream: a write reaches a `TestClock` sleep through
    /// `combineLatest`'s own task. `settle()` must wait until the sleep is registered,
    /// or the `advance` below misses it and the commit never happens.
    @Test func settleWaitsForCombineLatestTask() async {
        let clock = TestClock()
        let model = DebouncedCommitModel().withAnchor { $0.continuousClock = clock }
        await settle()
        await clock.advance(by: .milliseconds(250))
        await expect(model.committed == 1)

        hopDelay.setValue(0.3)
        defer { hopDelay.setValue(0) }
        model.a = 1
        await settle()
        await clock.advance(by: .milliseconds(249))
        await clock.advance(by: .milliseconds(1))
        await expect(model.committed == 2)
    }

    /// A model's own `Task {}`: `settle()` waits for it to finish.
    @Test func settleWaitsForPlainTask() async {
        let model = PlainTaskModel().withAnchor()
        await settle()
        model.startWork()
        await settle()
        #expect(model.value == 1)
    }

    /// A busy loop that outlives its test must not stall later tests. Here the loop is
    /// started in an inner `withModelTesting` scope and keeps running after that scope
    /// ends (as a timer loop on an `ImmediateClock`, in a model something else keeps
    /// alive, does). An unmet `expect` afterwards must fail at its normal grace. Before
    /// the scope's executor was retired, the loop's routed jobs kept the process-wide
    /// fail-gate shut and the `expect` hung until the trait's absolute ceiling.
    @Test func leakedBusyLoopDoesNotStallLaterExpect() async {
        let stop = LockIsolated(false)
        defer { stop.setValue(true) }
        await withModelTesting {
            Task {
                while !stop.value {
                    _ = await Task { 1 }.value
                }
            }
        }

        let model = PlainTaskModel().withAnchor()
        await withKnownIssue {
            await expect(model.value == 1)
        }
    }

    #if canImport(Darwin)
    /// A routed job must not run at a higher QoS than its task's priority, as it would
    /// not have on the global executor. In 1.3.4 routed jobs ran on the `.userInitiated`
    /// drain queue (OS 27), so a test's busy loop of plain tasks ran above the cooperative
    /// pool and starved every other test's work there (seen in a downstream app's tests).
    @Test func routedTaskDoesNotRunAboveItsPriority() async {
        let qos = await Task(priority: .medium) { qos_class_self() }.value
        #expect(qos.rawValue <= QOS_CLASS_DEFAULT.rawValue)
    }

    /// A routed job must not run below default QoS either: the test waits on it, and
    /// `.background` is the throttled darwinbg tier that a saturated CI runner can starve
    /// for minutes (a downstream app's test hung 180 s with its only queued work on two
    /// background threads that never ran).
    @Test(arguments: [TaskPriority.background, .utility])
    func routedLowPriorityTaskRunsAtDefaultQoS(_ priority: TaskPriority) async {
        let qos = await Task(priority: priority) { qos_class_self() }.value
        #expect(qos.rawValue >= QOS_CLASS_DEFAULT.rawValue)
    }

    /// Nor may it after a `Task.yield`, also when the task gets there before anyone awaits it
    /// (awaiting raises its priority). The resume then went to the pool's background queue,
    /// and `TestClock.advance`, which awaits such tasks, stood still on a busy machine.
    @Test(arguments: [TaskPriority.background, .utility])
    func routedLowPriorityTaskStaysAtDefaultQoSAfterYield(_ priority: TaskPriority) async {
        let hasStarted = LockIsolated(false)
        let task = Task.detached(priority: priority) {
            hasStarted.setValue(true)
            await Task.yield()
            return qos_class_self()
        }
        // Blocks instead of awaiting, so that the task yields first.
        while !hasStarted.value { usleep(1_000) }
        usleep(50_000)
        let qos = await task.value
        #expect(qos.rawValue >= QOS_CLASS_DEFAULT.rawValue)
    }

    /// Only tasks are raised: an actor called at low priority enqueues jobs of its own kind.
    @Test func lowPriorityActorWorkIsRouted() async {
        actor Counter {
            var count = 0
            func increment() { usleep(5_000); count += 1 }
        }
        let counter = Counter()
        await Task(priority: .background) {
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<4 { group.addTask { await counter.increment() } }
            }
        }.value
        #expect(await counter.count == 4)
    }
    #endif
}
