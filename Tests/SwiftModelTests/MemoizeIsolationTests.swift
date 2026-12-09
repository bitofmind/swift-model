import Testing
import ConcurrencyExtras
@testable import SwiftModel

/// Tests that pin how `node.memoize { … }` interacts with an outer active
/// `ModelAccess`. The behaviour matters because the outer access models the
/// SwiftUI / Observed / debug-collector observers that drive view invalidation;
/// if reads inside `produce` propagate to that outer access, view bodies end up
/// depending on the underlying state (e.g. `items`) rather than only on the
/// memoize sentinel key.
///
/// ## Background
///
/// Memoize calls into the internal `update()` helper, which selects one of two
/// observation paths:
///
/// - **`AccessCollector` path** (iOS 16 / macOS 13, or `disableMemoizeCoalescing`):
///   wraps `produce` in `usingActiveAccess(collector)`, hiding any outer
///   `ModelAccess` for the duration. The outer never sees the inner reads.
///
/// - **`withObservationTracking` path** (iOS 17+ default): wraps `produce` in
///   Apple's `withObservationTracking`. Apple's machinery is independent of
///   swift-model's active-access thread-local, so without an explicit
///   `usingActiveAccess(nil)` wrap the outer `ModelAccess` *also* sees every
///   property read inside `produce`.
///
/// The fix lives in `update()`'s `withObservationTracking` branch — it now
/// wraps `access()` in `usingActiveAccess(nil)` so the outer is shielded the
/// same way as the `AccessCollector` path. Apple's `_AccessList` tracking
/// (used by SwiftUI's body wrapper) is independent and continues to see the
/// reads at the registrar level; we can't suppress that from outside Apple's
/// API, but the swift-model-side leak is now closed.
@Suite(.modelTesting(exhaustivity: .off))
struct MemoizeIsolationTests {

    // MARK: Apple-level isolation (a SwiftUI body, an outer Observed or memoize)

    /// A cold memoize read inside an outer `withObservationTracking` must leave the outer
    /// depending on the memoize only. Observation merges a nested tracking's accesses into
    /// the enclosing one, and the memoize's first evaluation used to run its own tracking
    /// nested in the reader's, so a change to an input that left the memoized value the same
    /// still notified the reader, once.
    @Test func coldReadDoesNotLeakInputsToOuterTracking() async {
        guard #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) else { return }
        let model = BucketModel().withAnchor()
        let changed = LockIsolated(false)
        withObservationTracking {
            _ = model.bucket            // cold: the first read sets the memoize up
        } onChange: {
            changed.setValue(true)
        }
        model.value = 3                 // bucket stays 0
        await settle()
        #expect(!changed.value, "the outer tracking was notified for an input of the memoize")
        model.value = 12                // bucket 0 → 1
        await settle()
        #expect(changed.value)
        #expect(model.bucket == 1)
    }

    /// The same, one level down: a cold memoize read inside another memoize's first
    /// evaluation. The outer memoize must not take the inner one's inputs as its own, so an
    /// input change that leaves the inner value the same schedules no re-evaluation of the
    /// outer one. (A later *read* of the outer memoize recomputes it regardless: an inner
    /// memoize going dirty marks its readers dirty, see `MemoizeChainFreshnessTests`.)
    @Test func coldNestedMemoizeDoesNotLeakIntoOuterMemoize() async {
        guard #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) else { return }
        let model = BucketModel().withAnchor()
        #expect(model.label == "bucket 0")  // both cold
        await settle()
        let before = model.labelComputes.value
        model.value = 3                     // bucket stays 0
        await settle()
        #expect(model.labelComputes.value == before, "the outer memoize re-ran for an input of the inner one")
        #expect(model.label == "bucket 0")
    }

    /// The first evaluation is tracked by the shadow alone: a change right after it must
    /// still reach the memoize, on both the first and the following changes.
    @Test(arguments: UpdatePath.allCases)
    func coldMemoizeStillTracksItsInputs(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { BucketModel().withAnchor() }
        #expect(model.bucket == 0)
        model.value = 25
        await settle()
        #expect(model.bucket == 2)
        model.value = 5
        await settle()
        #expect(model.bucket == 0)
    }

    /// An outer observer created after the cold read still follows the memoize.
    @Test func observedOfColdMemoizeFollowsChanges() async {
        let model = BucketModel().withAnchor()
        let values = LockIsolated<[Int]>([])
        let task = Task {
            for await bucket in Observed({ model.bucket }) {
                values.withValue { $0.append(bucket) }
            }
        }
        defer { task.cancel() }
        try? await waitUntil(values.value == [0])
        model.value = 3
        model.value = 15
        try? await waitUntil(values.value == [0, 1])
        await settle()
        #expect(values.value == [0, 1])
    }

    @Test(arguments: UpdatePath.allCases)
    func produceReadsAreShieldedFromOuterAccess(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { IsolationModel().withAnchor() }
        let recorder = RecordingAccess()

        // Simulate an outer observer (e.g. a `ViewAccess` from `$model.debug`,
        // a debug collector, or a test access) running during a read of the
        // memoized property. We expect the recorder to see ONLY the memoize
        // sentinel — not `value`, which is read inside `produce`.
        usingActiveAccess(recorder) {
            _ = model.doubled
        }

        // The recorder should have seen exactly one IsolationModel read — the
        // memoize sentinel — not the underlying `value` access inside produce.
        // (We tolerate >=1 because `_ModelStateType` synthetic key paths fire
        // alongside writable ones; the relevant invariant is that no
        // *writable* IsolationModel state path was registered.)
        let writableHits = recorder.recordedWritablePaths.value
        #expect(
            writableHits.isEmpty,
            "Outer access saw \(writableHits) — memoize did not isolate produce's reads on \(updatePath)."
        )
    }

    /// Same property as the previous test, but exercising the **dirty-recompute**
    /// path: read once to establish the cache, mutate the dependency *outside*
    /// the recorder scope (so the mutation itself doesn't pollute the recorder),
    /// then read again under the recorder. The second read hits the dirty branch
    /// in `memoize`, which calls `produce` directly — without going through
    /// `update()`'s `observe()` wrap. This is the path the lazy-cache scheme
    /// requires to return a fresh value synchronously, and is where the iOS 17+
    /// registrar leak originates in practice (the cache-miss path is already
    /// isolated by Apple's `withObservationTracking` nesting inside `observe()`).
    @Test(arguments: UpdatePath.allCases)
    func dirtyRecomputeReadsAreShieldedFromOuterAccess(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { IsolationModel().withAnchor() }
        // Establish the cache (first access).
        _ = model.doubled
        // Mutate the dependency — marks the cache dirty.
        model.value = 5

        let recorder = RecordingAccess()
        usingActiveAccess(recorder) {
            _ = model.doubled   // hits the dirty-recompute path
        }

        let writableHits = recorder.recordedWritablePaths.value
        #expect(
            writableHits.isEmpty,
            "Outer access saw \(writableHits) — dirty-recompute path leaked produce's reads on \(updatePath)."
        )
    }

    /// `produce`'s OWN dependency tracking must continue to work — when the
    /// underlying property changes, the memoize cache invalidates and the next
    /// read recomputes. The isolation fix should not break this.
    @Test(arguments: UpdatePath.allCases)
    func memoizeInternalTrackingStillWorks(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { IsolationModel().withAnchor() }

        #expect(model.doubled == 0)
        #expect(model.computes.value == 1)

        model.value = 5

        // After the dependency mutates, the next read recomputes.
        await settle(model.doubled == 10)
        #expect(model.computes.value >= 2)
    }

    /// Stamped-access path — the scenario `@ObservedModel` actually drives in
    /// production. `usingActiveAccess(recorder)` (used by the tests above) sets
    /// only the task-local `ModelAccess.active`; `withAccess(recorder)` instead
    /// stamps the access onto the model value's `accessBox._reference?.access`,
    /// which `Context.willAccessDirect` consults as a fallback when no active
    /// task-local is set. The `usingActiveAccess(nil)` wrap in `observe()`
    /// clears only the task-local; the stamped reference still propagates and
    /// would fire the outer access for every read inside `produce` — that's
    /// the actual production leak `$model.debug(...)` on iOS 17+ hit when a
    /// memoized property's body touched other tracked state.
    ///
    /// The `isInsideMemoizeObserve` thread-local short-circuits the swift-model
    /// dispatch in `Context.willAccessDirect` regardless of which path the
    /// active access came from, closing the stamped variant of the leak as
    /// well.
    @Test(arguments: UpdatePath.allCases)
    func produceReadsAreShieldedFromStampedAccess(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { IsolationModel().withAnchor() }
        let recorder = RecordingAccess()
        // Stamp the recorder onto the model the same way `@ObservedModel.update`
        // does. Subsequent reads through `stamped.doubled` route through the
        // stamped reference — which is the path the `usingActiveAccess(nil)`
        // wrap in `observe()` cannot clear.
        let stamped = model.withAccess(recorder)

        _ = stamped.doubled

        let writableHits = recorder.recordedWritablePaths.value
        #expect(
            writableHits.isEmpty,
            "Stamped access saw \(writableHits) — memoize leaked produce's reads via the stamped chain on \(updatePath)."
        )
    }

    /// Same as the stamped-access test above but exercising the **dirty-recompute**
    /// branch. Mirror of `dirtyRecomputeReadsAreShieldedFromOuterAccess` for the
    /// `withAccess`-stamped path. Confirms `isInsideMemoizeProduce` (the
    /// dirty-path sibling of `isInsideMemoizeObserve`) also closes the leak
    /// when the stamped reference is the active-access source.
    @Test(arguments: UpdatePath.allCases)
    func dirtyRecomputeIsShieldedFromStampedAccess(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { IsolationModel().withAnchor() }
        // Establish the cache (first access) — no recorder yet.
        _ = model.doubled
        // Mutate the dependency outside the stamped scope — marks dirty.
        model.value = 5

        let recorder = RecordingAccess()
        let stamped = model.withAccess(recorder)

        _ = stamped.doubled    // hits the dirty-recompute path under stamping

        let writableHits = recorder.recordedWritablePaths.value
        #expect(
            writableHits.isEmpty,
            "Stamped access saw \(writableHits) — dirty-recompute leaked produce's reads via the stamped chain on \(updatePath)."
        )
    }
}

/// A minimal `ModelAccess` subclass that records which `(Model, path)` pairs
/// fire `willAccess`. Used by the isolation tests to verify the outer access
/// is not informed of reads inside `produce`.
private final class RecordingAccess: ModelAccess, @unchecked Sendable {
    let recordedWritablePaths = LockIsolated<[String]>([])

    init() {
        super.init(useWeakReference: false)
    }

    override var shouldPropagateToChildren: Bool { true }

    override func willAccess<M: Model, Value>(
        from context: Context<M>,
        at path: @autoclosure () -> (KeyPath<M._ModelState, Value> & Sendable)
    ) -> (() -> Void)? {
        let path = path()
        // Only count real writable state paths — synthetic key paths
        // (`[memoizeKey:]`, `[environmentKey:]`, etc.) have `fatalError()`
        // getters and don't represent "the user read this property of the
        // model." This mirrors the filter the debug collector applies.
        if path is WritableKeyPath<M._ModelState, Value> {
            recordedWritablePaths.withValue { $0.append("\(M.self).<\(Value.self)>") }
        }
        return nil
    }
}

@Model private struct BucketModel {
    var value: Int = 0
    let labelComputes = LockIsolated(0)

    var bucket: Int {
        node.memoize(for: "bucket") { value / 10 }
    }

    var label: String {
        node.memoize(for: "label") {
            labelComputes.withValue { $0 += 1 }
            return "bucket \(bucket)"
        }
    }
}

@Model private struct IsolationModel {
    var value: Int = 0
    let computes = LockIsolated(0)

    var doubled: Int {
        node.memoize(for: "doubled") {
            computes.withValue { $0 += 1 }
            return value * 2
        }
    }
}
