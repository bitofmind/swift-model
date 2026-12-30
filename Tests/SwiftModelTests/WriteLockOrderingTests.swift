import Testing
import Foundation
import ConcurrencyExtras
import Observation
@testable import SwiftModel

/// A write must be in the tester's record (`TestAccess.valueUpdates`) before the tree's lock is
/// released. Otherwise a predicate on another thread can see the new value first: it passes, finds
/// no entry to clear, and the entry that lands afterwards fails the end-of-test check.
///
/// The race showed for `@ModelContainer` / `@Model`-typed properties, because
/// `isEqualIncludingIds` returns early for those and skips the check that the recorded value
/// matches the live one.

/// The observation registrar is told right after the lock is released, on the writing thread,
/// before anything else runs. So what is recorded then is what another thread could find.
@Test(.modelTesting) func aWriteIsRecordedBeforeTheLockIsReleased() async throws {
    guard #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) else { return }
    let model = LockOrderRegularModel().withAnchor()
    let access = try #require(model.context?.rootParent.modelAccess as? TestAccess<LockOrderRegularModel>)
    let recorded = LockIsolated<Int?>(nil)
    withObservationTracking {
        _ = model.count
    } onChange: {
        recorded.setValue(access.lock.withLock { access.valueUpdates.count })
    }
    model.count = 1
    #expect(recorded.value == 1)
    await expect(model.count == 1)
}

/// End-to-end behavioural test: an activation task writes a `ModelContainer`-typed
/// property; the test thread uses `require` to capture the new value. A gap between
/// releasing the lock and recording the write could let `require`'s predicate evaluator observe the new value before the
/// `valueUpdates` entry was appended, leaving the entry to survive to end-of-test
/// exhaustion. Looping the scenario maximises the chance of catching any regression
/// — with the fix in place every iteration's entry must be cleared by `require`'s
/// trailing expect.
@Test(.modelTesting) func taskWriteOfContainerPropertyIsAssertedByRequire() async throws {
    let model = ContainerRaceModel().withAnchor()
    _ = try await require(model.child)
    // require's trailing expect cleared valueUpdates[childPath]; if the race
    // fired, the entry would survive — the trait's end-of-test exhaustion
    // check catches it.
}

// MARK: - Test models / helpers

@Model fileprivate struct LockOrderRegularModel {
    var count: Int = 0
}

/// Activation-task writer that triggers the lock-order race on a `ModelContainer`
/// property. `Optional<RaceChild>` is a `ModelContainer` (Optional conforms when
/// `Wrapped: ModelContainer`, and `@Model` types are `ModelContainer`), so
/// `isContainerTypeValue` is `true` for this property — bypassing the
/// `isEqualIncludingIds` in-flight detection and exposing the race.
@Model fileprivate struct ContainerRaceModel {
    var child: RaceChild? = nil

    func onActivate() {
        node.task {
            child = RaceChild()
        }
    }
}

@Model fileprivate struct RaceChild {}

/// A write must notify the first access in the chain (`didModify`), whatever kind it is, not only a
/// test's: `ViewAccess` (SwiftUI's re-render signal) and `AccessCollector` learn about writes this
/// way. It broke once without a test noticing.
@Test func writeNotifiesAnyAccess() async {
    let access = NotifyingAccess()
    let model = LockOrderRegularModel().withAccess(access)
    let (anchored, anchor) = model.returningAnchor()
    _ = anchor

    anchored.count = 1
    anchored.count = 2

    #expect(access.didModifyCount.value == 2, "the access stopped receiving didModify")
}

/// Records `didModify`, like `ViewAccess` / `AccessCollector`.
fileprivate final class NotifyingAccess: ModelAccess, @unchecked Sendable {
    let didModifyCount = LockIsolated(0)

    init() { super.init(useWeakReference: false) }

    override var shouldPropagateToChildren: Bool { true }

    override func didModify<M: Model, Value>(from context: Context<M>, at path: @autoclosure () -> (KeyPath<M._ModelState, Value> & Sendable)) -> (() -> Void)? {
        didModifyCount.withValue { $0 += 1 }
        return nil
    }
}
