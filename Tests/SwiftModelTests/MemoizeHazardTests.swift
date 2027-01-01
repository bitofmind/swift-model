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

    /// Hazard 32. A read can store a newer value while a background re-evaluation holds an older
    /// one. Storing the older one over it left an entry that looked clean, so the next read went
    /// back to the older value. The re-evaluation must keep the newer value, and still tell
    /// observers about it: the read stored it silently.
    @Test(arguments: UpdatePath.allCases)
    func anOlderReevaluationKeepsTheValueANewerReadStored(updatePath: UpdatePath) async throws {
        let model = updatePath.withOptions { CountingModel().withAnchor() }
        #expect(model.doubled == 2)

        model.gate.arm()
        model.value = 2                         // the re-evaluation reads 2, then is held
        try await waitUntil(model.gate.isHeld)

        let blocker = blockQueue()              // keeps the next re-evaluation from repairing it
        model.value = 3
        #expect(model.doubled == 6)             // stored by the read, silently
        #expect(model.notifiedDoubled == 2)
        model.gate.release()
        try await waitUntil(model.notifiedDoubled != 2)

        #expect(model.doubled == 6)             // was 4
        #expect(model.notifiedDoubled == 6)
        blocker.signal()
        await idle()
        #expect(model.doubled == 6)
    }

    /// Hazard 33. An observer reads the memoize between a change and the change back. Its read
    /// is silent, and the re-evaluation then finds the value observers were last notified about,
    /// so it told nobody: the observer kept the value in between for good.
    @Test(arguments: UpdatePath.allCases)
    func anObserverThatReadTheValueInBetweenIsToldItChangedBack(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { CountingModel().withAnchor() }
        #expect(model.doubled == 2)

        let blocker = blockQueue()
        model.value = 2
        let seen = LockIsolated<[Int]>([])
        let (cancel, _) = observeDoubled(model, seen)
        #expect(seen.value == [4])
        model.value = 1
        blocker.signal()
        await idle()

        #expect(seen.value.last == 2)
        cancel()
    }

    /// Hazard 33, with a re-evaluation held while the value changes and changes back, so it
    /// finds a newer stored value (hazard 32) that equals the last notified one.
    @Test(arguments: UpdatePath.allCases)
    func anObserverIsToldItChangedBackByAnOvertakenReevaluation(updatePath: UpdatePath) async throws {
        let model = updatePath.withOptions { CountingModel().withAnchor() }
        #expect(model.doubled == 2)

        model.gate.arm()
        model.value = 2                         // the re-evaluation reads 2, then is held
        try await waitUntil(model.gate.isHeld)
        let seen = LockIsolated<[Int]>([])
        let (cancel, _) = observeDoubled(model, seen)
        #expect(seen.value == [4])
        model.value = 1
        #expect(model.doubled == 2)             // stored by the read, silently
        model.gate.release()
        await idle()

        #expect(seen.value.last == 2)
        cancel()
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

    // MARK: - Memoize reads memoize

    /// Hazard 7. A memoize that reads another memoize must be fresh right after a write, before
    /// the inner memoize's background re-evaluation has run. The queue is blocked, so every
    /// read below comes before it; without the reader edges (`memoizeDependents`), the outer
    /// memoizes would serve their cached values.
    @Test(arguments: UpdatePath.allCases)
    func aMemoizeReadingAMemoizeIsFreshBeforeTheInnerReevaluation(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { ChainedModel().withAnchor() }
        #expect(model.outer == 21)

        var blocker = blockQueue()
        model.base = 2
        #expect(model.middle == 40)
        #expect(model.outer == 41)
        model.base = 3
        #expect(model.outer == 61)
        blocker.signal()
        await idle()
        #expect(model.outer == 61)

        blocker = blockQueue()
        model.base = 4
        #expect(model.outer == 81)
        blocker.signal()
        await idle()
        #expect(model.outer == 81)
    }

    /// Hazard 8. An inner memoize first read during an outer memoize's inline (dirty-read)
    /// recompute must still track its own inputs. That recompute suppresses tracking, and the
    /// inner memoize's first evaluation used to inherit it: it registered nothing and never
    /// saw another change.
    @Test(arguments: UpdatePath.allCases)
    func aMemoizeFirstReadDuringAnInlineRecomputeTracksItsInputs(updatePath: UpdatePath) async {
        let model = updatePath.withOptions { SwitchingMemoModel().withAnchor() }
        #expect(model.selected == 2)

        var blocker = blockQueue()
        model.useSecond = true
        #expect(model.selected == 30)       // inline recompute: `secondMemo`'s first read
        blocker.signal()
        await idle()

        blocker = blockQueue()
        model.second = 4
        #expect(model.secondMemo == 40)
        #expect(model.selected == 40)
        blocker.signal()
        await idle()
        #expect(model.selected == 40)
    }

    /// Readers on other models leave no edges behind when they are removed. An edge lives in
    /// the inner memoize's context; it used to stay there (a closure, and a dirty mark per
    /// change) until that context itself went away.
    @Test func removedReadersLeaveNoEdgesOnTheMemoizeTheyRead() async throws {
        let parent = SharedMemoParent(rows: (0..<4).map { _ in ReaderRow() }).withAnchor()
        for row in parent.rows { #expect(row.scaled == 20) }
        #expect(parent.readerEdgeCount == 4)

        parent.rows.removeLast(3)
        #expect(parent.readerEdgeCount == 1)

        parent.rows.append(ReaderRow())
        #expect(parent.rows[1].scaled == 20)
        #expect(parent.readerEdgeCount == 2)
        parent.base = 2
        #expect(parent.rows[0].scaled == 40)
        #expect(parent.rows[1].scaled == 40)

        parent.rows = []
        // The write above queued re-evaluations. One already running when its row is removed
        // can add its edge back for a moment, until it sees that the row is gone.
        await idle()
        #expect(parent.readerEdgeCount == 0)
    }

    // MARK: - Teardown racing a re-evaluation

#if DEBUG
    /// Hazard 15. A background re-evaluation that passed its cancellation check, then waited
    /// for the tree lock while a teardown ran, must not run `produce()` on the removed model.
    /// It did, and a producer that fell back to a fresh model when it found no ancestor then
    /// reported "unanchored model node" from the background queue, unattributed to any test.
    /// The test holds the re-evaluation at that point (a DEBUG hook) and runs the whole
    /// teardown meanwhile.
    @Test func aReevaluationHeldAcrossATeardownDoesNotRunTheProducer() async throws {
        let parent = withModelOptions([.memoizeReevaluationHook]) { AncestorParent(child: AncestorReader()).withAnchor() }
        let child = try #require(parent.child)
        #expect(child.parentValue == 1)
        let childContext = ObjectIdentifier(try #require(child.node._context))

        let arrived = LockIsolated(false)
        let proceed = DispatchSemaphore(value: 0)
        _memoizeReevaluationWillCheckTeardown.setValue { context in
            guard ObjectIdentifier(context) == childContext else { return }
            arrived.setValue(true)
            _ = proceed.wait(timeout: .now() + 10)
        }
        defer { _memoizeReevaluationWillCheckTeardown.setValue(nil) }

        parent.value = 2                    // the child's memoize re-evaluates, and is held
        try await waitUntil(arrived.value)
        parent.child = nil                  // the whole teardown runs meanwhile
        proceed.signal()
        await idle()

        #expect(child.produceCount.value == 1, "produce() ran on the removed model")
    }

    /// Hazard 31. A dependency changes during the first evaluation, and the re-evaluation that
    /// starts overtakes it: the first evaluation's result is dropped as outdated, while the
    /// re-evaluation has not stored its own yet. Finding no entry, the first evaluation took
    /// the memoize for removed and cancelled its tracking. The re-evaluation then stored a
    /// clean entry that no later change reached.
    /// The test holds the re-evaluation when it has its value but has not stored it (a DEBUG hook).
    @Test func reevaluationOvertakingTheFirstEvaluationKeepsTracking() async throws {
        let model = OvertakenModel().withAnchor()
        let proceed = DispatchSemaphore(value: 0)
        let isHeld = LockIsolated(false)
        _updateWillDeliver.setValue { [reevaluationIsHeld = model.reevaluationIsHeld, thread = model.reevaluationThread] in
            // Other tests' re-evaluations come through here too.
            guard thread.value == ObjectIdentifier(Thread.current), isHeld.withValue({ held in defer { held = true }; return !held }) else { return }
            reevaluationIsHeld.signal()
            _ = proceed.wait(timeout: .now() + 10)
        }
        defer { _updateWillDeliver.setValue(nil) }

        let first = model.doubled
        #expect(isHeld.value)
        #expect(first == 2 || first == 4)
        // No read here: it would find no entry either, and set up tracking of its own.
        proceed.signal()
        await idle()
        #expect(model.doubled == 4)

        model.value = 10
        #expect(model.doubled == 20)        // was 4, for good
        await idle()
        model.value = 11
        #expect(model.doubled == 22)
    }
#endif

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

    private func observeDoubled(_ model: CountingModel, _ seen: LockIsolated<[Int]>) -> (cancel: @Sendable () -> Void, forceNextUpdate: @Sendable () -> Void) {
        update(initial: true, isSame: nil, useCoalescing: true) {
            model.doubled
        } onUpdate: { value in
            seen.withValue { $0.append(value) }
        }
    }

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

    var notifiedDoubled: Int? {
        let context = node._context!
        return context.lock { context._memoizeCache[AnyHashableSendable("doubled")]?.notifiedValue as? Int }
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

@Model private struct ChainedModel {
    var base = 1
    var inner: Int { node.memoize(for: "inner") { base * 2 } }
    var middle: Int { node.memoize(for: "middle") { inner * 10 } }
    var outer: Int { node.memoize(for: "outer") { middle + 1 } }
}

@Model private struct SwitchingMemoModel {
    var useSecond = false
    var first = 1
    var second = 3
    var firstMemo: Int { node.memoize(for: "first") { first * 2 } }
    var secondMemo: Int { node.memoize(for: "second") { second * 10 } }
    var selected: Int { node.memoize(for: "selected") { useSecond ? secondMemo : firstMemo } }
}

@Model private struct SharedMemoParent {
    var base = 1
    var rows: [ReaderRow]
    var doubled: Int { node.memoize(for: "doubled") { base * 2 } }

    var readerEdgeCount: Int {
        let context = node._context!
        return context.lock { context.memoizeDependents[AnyHashableSendable("doubled")]?.count ?? 0 }
    }
}

@Model private struct ReaderRow: Identifiable {
    let id = UUID()
    var scaled: Int {
        node.memoize(for: "scaled") {
            (node.mapHierarchy(for: .ancestors) { $0 as? SharedMemoParent }.first?.doubled ?? 0) * 10
        }
    }
}

@Model private struct AncestorParent {
    var value = 1
    var child: AncestorReader?
}

@Model private struct AncestorReader {
    let produceCount = LockIsolated(0)
    var parentValue: Int {
        node.memoize(for: "parentValue") {
            produceCount.withValue { $0 += 1 }
            return node.mapHierarchy(for: .ancestors, transform: { $0 as? AncestorParent }).first?.value ?? -1
        }
    }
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
#if DEBUG
/// The first evaluation of `doubled` changes `value`, then waits until the re-evaluation that
/// starts is about to store its result.
@Model private struct OvertakenModel {
    var value = 1
    let reevaluationIsHeld = DispatchSemaphore(value: 0)
    let reevaluationThread = LockIsolated<ObjectIdentifier?>(nil)

    var doubled: Int {
        node.memoize(for: "doubled") {
            let current = value
            if current == 1 {
                value = 2
                _ = reevaluationIsHeld.wait(timeout: .now() + 10)
            } else if current == 2, reevaluationThread.value == nil {
                reevaluationThread.setValue(ObjectIdentifier(Thread.current))
            }
            return current * 2
        }
    }
}
#endif
#endif
