import Testing
import Foundation
@testable import SwiftModel
import Dependencies

// WASI has neither `Thread` nor `DispatchSemaphore`, and no second thread to deadlock with.
#if !os(WASI)

/// Regression for the 1.10.0–1.10.3 test hang (a downstream app's tests stalled until
/// xcodebuild's 180 s allowance killed them; the stall watchdog's `sample` showed it).
///
/// `AnyContext.dependency(for:)` sets up and activates a dependency model with the model
/// tree's lock held. When the dependency's `onActivate` starts a task, `modelTaskCreated`
/// runs the `.racyReads` hook, which took the test's `TestAccess` lock: tree lock, then
/// test lock. A writer on another thread takes them the other way round
/// (`acquireWriteLock`, then the tree's lock in `beginDirectWrite`), so the test body and
/// the model's own tasks deadlocked. The hook now uses its own leaf lock.
@Model private struct TaskStartingDependency: Sendable {
    var ticks = 0
    func onActivate() {
        node.task {}
    }
}

extension TaskStartingDependency: DependencyKey {
    static let liveValue = TaskStartingDependency()
    static let testValue = TaskStartingDependency()
}

extension DependencyValues {
    fileprivate var taskStartingDependency: TaskStartingDependency {
        get { self[TaskStartingDependency.self] }
        set { self[TaskStartingDependency.self] = newValue }
    }
}

@Model private struct DependencyHost: Sendable {
    /// Resolves the dependency on first use, as `node.someDependency` in model code does.
    func resolve() -> Int {
        node.taskStartingDependency.ticks
    }
}

private final class TimedOut: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@Suite(.modelTesting(exhaustivity: .off))
struct RacyReadsLockOrderTests {
    /// Another thread holds the test's write lock, as a writer does before it takes the
    /// tree's lock. Resolving the dependency (its activation starts a task under the tree's
    /// lock) must not wait for that lock. Before the fix it waited until the other thread
    /// gave up, after 10 s.
    @Test func activatingADependencyThatStartsATaskDoesNotWaitForTheTestLock() async throws {
        let model = DependencyHost().withAnchor()
        let access = try #require(model.node._context?.fallbackTestAccess)
        let timedOut = resolveWhileTheTestLockIsHeld(model: model, access: access)
        #expect(!timedOut, "resolving the dependency waited for the test's write lock: lock-order inversion")
    }

    /// Synchronous on purpose: it runs on the test body's task (the hook only acts there),
    /// and `DispatchSemaphore.wait` is not available in an async function.
    private func resolveWhileTheTestLockIsHeld(model: DependencyHost, access: ModelAccess) -> Bool {
        let held = DispatchSemaphore(value: 0)
        let resolved = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let timedOut = TimedOut()
        let thread = Thread {
            access.acquireWriteLock()
            held.signal()
            if resolved.wait(timeout: .now() + 10) == .timedOut { timedOut.set() }
            access.releaseWriteLock()
            finished.signal()
        }
        thread.start()
        held.wait()
        _ = model.resolve()
        resolved.signal()
        finished.wait()
        return timedOut.isSet
    }
}
#endif
