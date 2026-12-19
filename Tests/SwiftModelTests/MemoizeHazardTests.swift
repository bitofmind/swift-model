#if canImport(Dispatch)
import Dispatch
import Foundation
import Testing
import ConcurrencyExtras
@testable import SwiftModel

/// Deterministic tests for memoize hazards that were covered only by stress loops, or not
/// at all. See `Docs/Contributing/Memoize.md` for the full hazard list and which test pins
/// each one.
///
/// Every race is staged rather than hoped for: each test gets its own background queue
/// (`.backgroundCallIsolation`), and blocks it, or holds a `produce()`, at the exact
/// point the race needs. Nothing sleeps.
///
/// Not `.modelTesting`: these tests count raw `produce()` calls and inspect the cache entry,
/// and must run the background queue themselves.
@Suite(.serialized, .backgroundCallIsolation)
struct MemoizeHazardTests {

    // MARK: - Recompute counts (today's baseline)

    // These pin what memoize does today, not what it should do. A lazy memoize (one that
    // waits for a read before re-evaluating, when nothing has read it since its last
    // notification) would change the first and the last of them on purpose.

    /// A memoize re-evaluates in the background after every dependency change, whether or
    /// not anything reads it again.
    @Test(arguments: UpdatePath.allCases)
    func reevaluatesAfterEveryWriteWithoutAReader(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { CountingModel().withAnchor() }
        #expect(model.doubled == 2)
        for value in 2...6 {
            model.value = value
            await idle()
        }
        #expect(model.produceCount.value == 6)
        #expect(model.doubled == 12)
        #expect(model.produceCount.value == 6)
    }

    /// Writes made while the background re-evaluation is still queued are coalesced into it.
    @Test(arguments: UpdatePath.allCases)
    func writesWhileTheReevaluationIsQueuedCoalesce(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { CountingModel().withAnchor() }
        #expect(model.doubled == 2)
        let blocker = blockQueue()
        for value in 2...6 {
            model.value = value
        }
        blocker.signal()
        await idle()
        #expect(model.produceCount.value == 2)
        #expect(model.doubled == 12)
        #expect(model.produceCount.value == 2)
    }

    /// A read that comes before the queued re-evaluation computes the value, and the
    /// re-evaluation then computes it again.
    @Test(arguments: UpdatePath.allCases)
    func aReadBeforeTheReevaluationComputesTwice(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { CountingModel().withAnchor() }
        #expect(model.doubled == 2)
        let blocker = blockQueue()
        model.value = 2
        #expect(model.doubled == 4)
        #expect(model.produceCount.value == 2)
        blocker.signal()
        await idle()
        #expect(model.produceCount.value == 3)
        #expect(model.doubled == 4)
        #expect(model.produceCount.value == 3)
    }

    // MARK: - Re-tracking

    /// A read stores its fresh value and marks the entry clean before the queued
    /// re-evaluation runs. That re-evaluation must still run `produce()` and re-register
    /// the dependencies; if it saw a clean entry and served the cached value instead, it
    /// would read nothing, every subscription would be dropped, and no later write would
    /// reach the memoize. (Fixed by `isInsideAsyncPerformUpdate`; until now pinned only by
    /// loops that hoped for the read to win.)
    @Test(arguments: UpdatePath.allCases)
    func reevaluationAfterADirtyReadStillTracks(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { CountingModel().withAnchor() }
        #expect(model.doubled == 2)
        let blocker = blockQueue()
        model.value = 2
        #expect(model.doubled == 4)     // the read cleans the entry
        blocker.signal()
        await idle()                    // the queued re-evaluation runs on a clean entry

        model.value = 3
        #expect(model.doubled == 6)
        await idle()
        model.value = 4
        #expect(model.doubled == 8)
    }

    // MARK: - Versioned dirty state

    /// A write that lands while a background re-evaluation is inside `produce()` is not part
    /// of that evaluation's result. Storing the result must leave the entry dirty, so a read
    /// before the next re-evaluation recomputes instead of serving the older value.
    @Test func writeDuringABackgroundReevaluationKeepsTheEntryDirty() async throws {
        let model = CountingModel().withAnchor()
        #expect(model.doubled == 2)

        model.gate.arm()
        model.value = 2                         // the re-evaluation reads 2, then is held
        try await waitUntil(model.gate.isHeld)

        let blocker = blockQueue()              // queued behind the held re-evaluation
        model.value = 3                         // schedules the next one, behind the blocker
        model.gate.release()
        try await waitUntil(model.cachedDoubled == 4)

        #expect(model.isDoubledDirty)
        #expect(model.doubled == 6)
        blocker.signal()
        await idle()
        #expect(model.doubled == 6)
    }

    // MARK: - Reset and teardown racing an evaluation

    /// `resetMemoization` cancels a memoize's tracking and removes its entry. A background
    /// re-evaluation already inside `produce()` used to store its result as a new, clean
    /// entry with no tracking behind it, so the memoize never saw another dependency change.
    @available(*, deprecated, message: "Tests the deprecated resetMemoization(for:)")
    @Test func resetDuringABackgroundReevaluationLeavesNoStaleEntry() async throws {
        let model = CountingModel().withAnchor()
        #expect(model.doubled == 2)

        model.gate.arm()
        model.value = 2
        try await waitUntil(model.gate.isHeld)

        model.resetDoubled()
        model.gate.release()
        await idle()

        model.value = 3
        #expect(model.doubled == 6)
        model.value = 4
        #expect(model.doubled == 8)
    }

    /// A model removed while its memoize's first evaluation runs (without the tree lock, on
    /// another thread). The evaluation finishes after the teardown has cleared the cache and
    /// cancelled its entries; it must not leave an entry, or tracking, on the dead context.
    @Test func removalDuringTheFirstEvaluationLeavesNoEntry() async throws {
        let parent = ParentModel(child: CountingModel()).withAnchor()
        let child = try #require(parent.child)
        let context = try #require(child.node._context)

        child.gate.arm()
        let read = LockIsolated<Int?>(nil)
        Thread.detachNewThread { read.setValue(child.doubled) }
        try await waitUntil(child.gate.isHeld)

        parent.child = nil
        child.gate.release()
        try await waitUntil(read.value != nil)

        #expect(read.value == 2)
        #expect(context.lock { context._memoizeCache.isEmpty })
    }

    // MARK: - Isolation

#if DEBUG
    /// A cold read of a memoize with `debug:` set runs `produce()` a second time, through the
    /// debug collector. That run, like the first, must not leak the memoize's inputs to the
    /// reader's own tracking (see `MemoizeIsolationTests.coldReadDoesNotLeakInputsToOuterTracking`).
    @Test func debugColdReadDoesNotLeakInputsToOuterTracking() async {
        guard #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) else { return }
        let model = DebugBucketModel().withAnchor()
        let changed = LockIsolated(false)
        withObservationTracking {
            _ = model.bucket
        } onChange: {
            changed.setValue(true)
        }
        model.value = 3                 // bucket stays 0
        await idle()
        #expect(!changed.value, "the outer tracking was notified for an input of the memoize")
        model.value = 12                // bucket 0 → 1
        await idle()
        #expect(changed.value)
        #expect(model.bucket == 1)
    }
#endif

    // MARK: - Helpers

    private func idle() async {
        await backgroundCall.waitUntilIdle(deadline: _monotonicNs() + 10_000_000_000)
    }

    /// Blocks this test's background queue until the returned semaphore is signalled
    /// (bounded, so a failing test can't wedge it).
    private func blockQueue() -> DispatchSemaphore {
        let blocker = DispatchSemaphore(value: 0)
        backgroundCall { _ = blocker.wait(timeout: .now() + 10) }
        return blocker
    }
}

/// Holds the next `produce()` that passes it, until released.
private final class Gate: @unchecked Sendable {
    private let state = LockIsolated((armed: false, held: false))
    private let semaphore = DispatchSemaphore(value: 0)

    var isHeld: Bool { state.value.held }

    func arm() { state.withValue { $0.armed = true } }

    func pass() {
        let armed = state.withValue { state -> Bool in
            defer { state.armed = false }
            if state.armed { state.held = true }
            return state.armed
        }
        // Bounded, so a failing test can't wedge the thread it holds.
        if armed { _ = semaphore.wait(timeout: .now() + 10) }
    }

    func release() { semaphore.signal() }
}

@Model private struct CountingModel {
    var value = 1
    let gate = Gate()
    let produceCount = LockIsolated(0)

    var doubled: Int {
        node.memoize(for: "doubled") {
            produceCount.withValue { $0 += 1 }
            let value = value
            gate.pass()
            return value * 2
        }
    }

    var cachedDoubled: Int? {
        let context = node._context!
        return context.lock { context._memoizeCache[AnyHashableSendable("doubled")]?.value as? Int }
    }

    var isDoubledDirty: Bool {
        let context = node._context!
        return context.lock { context._memoizeCache[AnyHashableSendable("doubled")]?.isDirty ?? false }
    }

    @available(*, deprecated)
    func resetDoubled() {
        node.resetMemoization(for: "doubled")
    }
}

@Model private struct ParentModel {
    var child: CountingModel?
}

#if DEBUG
private final class SilentPrinter: TextOutputStream, Sendable {
    func write(_ string: String) {}
}

@Model private struct DebugBucketModel {
    var value = 1
    var bucket: Int {
        node.memoize(for: "bucket", debug: DebugOptions(printer: SilentPrinter())) { value / 10 }
    }
}
#endif
#endif
