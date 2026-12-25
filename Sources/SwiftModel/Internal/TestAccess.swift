import Foundation
#if canImport(Dispatch)
import Dispatch
#endif
import CustomDump
import IssueReporting
import Dependencies

/// Returns the current monotonic time in nanoseconds.
/// Uses DispatchTime on platforms that have it; falls back to ProcessInfo.systemUptime on WASI.
private func monotonicNanoseconds() -> UInt64 {
    #if canImport(Dispatch)
    return DispatchTime.now().uptimeNanoseconds
    #else
    return UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
    #endif
}

/// Suspends briefly and resumes on the next scheduler round.
///
/// On Apple platforms, uses a GCD hop (`DispatchQueue.global().async`) which fires a
/// kernel-level callback in <1 ms regardless of Swift cooperative thread pool saturation.
/// macOS runs tests in parallel (`--parallel`), so `Task.yield()` can stall for seconds
/// under heavy concurrent load — making it unsuitable for calibration.
///
/// On Linux, tests run serially (`--no-parallel`) so the cooperative pool is not saturated,
/// and `Task.yield()` is fast. More importantly, on Linux the `@MainActor` executor is
/// backed by the cooperative pool's main thread — `Task.yield()` allows pending `@MainActor`
/// tasks (e.g. OT-path memoize recomputes queued by `MainCallQueue`) to run before we
/// evaluate predicates. A GCD hop bypasses the cooperative pool and those tasks never get
/// a scheduling opportunity within the `expect()` loop.
func yieldToScheduler() async {
    #if os(Linux) || (!canImport(Dispatch))
    await Task.yield()
    #else
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        DispatchQueue.global().async { c.resume() }
    }
    #endif
}

// MARK: - How expect works
//
// `expect { predicate }` is a register-and-wait reactive primitive:
//
//   1. Builds a `TesterAssertContext` and a fresh `EvalSnapshot`, then calls
//      `awaitPredicate(deadlineNs:evaluate:)` with an evaluator closure that
//      runs the predicates inside `TesterAssertContextBase.$assertContext` +
//      `usingActiveAccess(self)`.
//
//   2. The evaluator runs INITIALLY on the caller's thread (inside
//      TestAccess.lock) and on every SUBSEQUENT activity from
//      `_noteActivity` (also inside the lock). Reading any @Model property
//      during evaluation fires willAccess<M,V>, which (with the assert
//      context active) appends an Access entry with the full root-relative
//      keypath, the current value, and an `apply` closure that writes that
//      value back into a Root snapshot.
//
//   3. If ALL predicates pass, the evaluator runs `isEqualIncludingIds` to
//      verify the model has actually settled at those values — not just
//      transiently true. If IDs don't match (a backgroundCall batch is still
//      in flight), the evaluator returns false and waits for the next
//      activity; the bg drain will fire didModify, which fires
//      _noteActivity, which re-invokes the evaluator.
//
//   4. On settlement, the evaluator clears each asserted path from
//      valueUpdates, advances expectedState, captures the cleaned-up
//      valueUpdates snapshot, and returns true. `awaitPredicate` resumes
//      the caller with `.passed`; `expect` then runs the exhaustion check
//      OUTSIDE the lock (diffMessage walks customMirror which re-acquires
//      the lock — deadlock-prone if held cross-thread).
//
//   5. If the deadline elapses before the evaluator returns true,
//      `awaitPredicate` resumes with `.timeout` and `expect` reports the
//      latest failure snapshot.
//
// Race elimination: predicate eval and activity bookkeeping both happen
// inside the SAME TestAccess.lock. There's no window where activity can
// fire between "we evaluated and it failed" and "we registered to be
// notified" — replaces the old poll-loop's `_activityCounter` /
// `missedActivityCheck` mechanism with structural impossibility.
//
// State lifecycle:
//   - lastState    : always up to date — updated by didModify whenever any property changes.
//   - expectedState: advances one assert at a time — updated only when an assert passes.
//   - valueUpdates : pending un-asserted changes — entries are removed when asserted.

/// Test-only overrides.
enum TestAccessOverrides {
    /// Meta-test override for the drive's runaway-fire bound (see
    /// `TestAccess._settleRunawayFireBound`), so runaway-detection tests can
    /// trigger on a few hundred fires instead of burning the real bound.
    @TaskLocal static var settleRunawayFireBound: Int? = nil
    /// Meta-test override for how long a test must be quiet on its own before an unmet
    /// `expect` fails while other tests are busy (`TestAccess._expectOwnQuietBoundNs`).
    @TaskLocal static var expectOwnQuietBoundNanoseconds: UInt64? = nil
    /// Meta-test override for the silence `expect` requires before it fails
    /// (`TestAccess._expectGraceNs`).
    @TaskLocal static var expectGraceNanoseconds: UInt64? = nil
}

// Key for tracking context storage writes on dependency models (which have no root-relative keypath).
// Combines the context's identity with the per-model context path so distinct storage
// keys on distinct dependency model contexts produce distinct entries.
private struct DependencyMetadataKey: Hashable, @unchecked Sendable {
    let contextID: ObjectIdentifier
    let path: AnyKeyPath

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.contextID == rhs.contextID && lhs.path == rhs.path
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(contextID)
        hasher.combine(path)
    }
}

final class TestAccess<Root: Model>: ModelAccess, @unchecked Sendable {
    /// The tree's own lock (`context.lock`), not a second one, so the two can't be taken in
    /// the wrong order. `acquireWriteLock()` therefore re-enters the lock its caller takes next.
    let lock: NSRecursiveLock
    let context: Context<Root>

    // The most recent fully-settled snapshot of the root model. Updated by didModify
    // on every property write, so it always reflects the current live state.
    var lastState: Root

    // The baseline snapshot as of the last passed assert. The exhaustion check diffs
    // expectedState against lastState to catch unasserted changes.
    var expectedState: Root

    var exhaustivity: _ExhaustivityBits = .full
    /// The diagnostics the test turned on (`.modelTesting(diagnostics:)`). Guarded by `lock`.
    var diagnostics: _DiagnosticBits = []
    /// Whether `.racyReads` is on, for the read path without the lock. Fixed at init,
    /// before the model activates and its tasks start reading.
    let _racyReadsEnabled: Bool
    /// Whether `.readsAfterSettle` is on. Fixed at init.
    let _readsAfterSettleEnabled: Bool
    /// `.racyReads` bookkeeping. Guarded by `racyLock`, not `lock`.
    var racyReadState = RacyReadState()
    /// Guards `racyReadState`. A leaf lock: nothing else is locked while it is held, apart
    /// from the racy-read caches' own leaf locks. It must not be `lock`: the racy-read hooks
    /// run with the model tree's lock held (`modelTaskCreated` from an `onActivate` that a
    /// dependency's setup runs under `AnyContext.dependency(for:)`'s lock), and writers take
    /// `lock` before the tree's lock (`acquireWriteLock`), so taking `lock` there inverted
    /// the order and deadlocked the test (1.10.0–1.10.3).
    let racyLock = NSLock()
    var showSkippedAssertions: Bool {
        get { diagnostics.contains(.skippedAssertions) }
        set { if newValue { diagnostics.insert(.skippedAssertions) } else { diagnostics.remove(.skippedAssertions) } }
    }
    /// While a settle reports what it is about to discard (`.settleDiscards`): the categories
    /// it resets. Every report then becomes a diagnostic (a warning). Guarded by `lock`.
    var settleDiscardReport: _ExhaustivityBits?

    // Provenance appended to exhaustion failures when the enclosing scope overrode the
    // exhaustivity it inherited. Without it the failure lands on the `withAnchor()` line
    // and names neither the policy nor the scope that set it. Guarded by `lock`.
    private var exhaustionNote: String?

    // Pending unasserted state transitions, keyed by root-relative keypath. Populated by
    // didModify; front entries are consumed when the corresponding path is asserted. Any
    // remaining entries at exhaustion time are reported as failures.
    //
    // Each write appends a new entry to the FIFO queue for that path, preserving all
    // intermediate transitions. The front of the queue is the oldest unasserted transition.
    var valueUpdates: [PartialKeyPath<Root>: [ValueUpdate]] = [:]

    // Pending unasserted context storage writes on dependency models. Dependency models have no
    // root-relative WritableKeyPath (they live in dependencyContexts, not children), so
    // their context storage updates are tracked here rather than in valueUpdates.
    private var dependencyMetadataUpdates: [DependencyMetadataKey: ValueUpdate] = [:]

    // Same as dependencyMetadataUpdates but for preference storage writes on dependency models.
    private var dependencyPreferenceUpdates: [DependencyMetadataKey: ValueUpdate] = [:]

    // Per-(context, path) write-ordering counters. Keyed by the same DependencyMetadataKey
    // used for dependency storage so we re-use the existing struct.
    //
    // Each didModify call captures `context.modificationCount` (already post-incremented
    // before `Context.finishWrite` captures the callback) as `mySeqNum`. The post-lock closure then
    // checks — under the TestAccess lock — whether a later modification (higher seqNum) has
    // already written for this (context, path) pair. If so, the earlier closure's write is
    // discarded, preventing a stale value from permanently corrupting `lastState`.
    //
    // This is the fix for the following race with 10 concurrent `count += 1` calls:
    //   T1 modifies count to 1 (seqNum=1), releases lock, closure reads count=1 (before T10).
    //   T10 modifies count to 10 (seqNum=10), closure writes lastState.count=10.
    //   T1's closure acquires TestAccess lock after T10 → seqNum=1 < lastWritten=10 → rejected.
    //
    // The key is the context's address, which a later context can reuse once this one is
    // freed (a model rebuilt in place often lands on the same address). Its counter starts
    // again from zero, so each entry remembers its context weakly: an entry whose context
    // is gone belongs to a dead context and doesn't order the new one's writes.
    private var lastWriteSeqNums: [DependencyMetadataKey: WriteSeqNum] = [:]

    private struct WriteSeqNum {
        var seqNum: Int
        weak var context: AnyContext?
    }

    /// Records `seqNum` as the latest write to `key` and returns true, unless a later
    /// write from the same context is already recorded. Call under `lock`.
    private func claimWrite(_ key: DependencyMetadataKey, seqNum: Int, context: AnyContext) -> Bool {
        if let last = lastWriteSeqNums[key], last.context === context, last.seqNum >= seqNum {
            return false
        }
        lastWriteSeqNums[key] = WriteSeqNum(seqNum: seqNum, context: context)
        return true
    }

    var events: [Event] = []
    var probes: [TestProbe] = []
    /// The exhaustivity audit's own record of writes; nil unless the audit is on. See `ExhaustivityAudit`.
    let auditShadow: ExhaustivityAudit.Shadow?
    let fileAndLine: FileAndLine

    // (context, path) pairs for which a read-only-path wake subscription has been
    // registered — see `registerReadOnlyPathWake`. Dedup only; the subscriptions
    // themselves live in each context's modifyCallbacks (with `[weak self]`) and
    // die with the context, so no cancellation handles are stored here. Each entry
    // remembers its context weakly: a later context at the same address needs its own
    // subscription (see `lastWriteSeqNums`).
    private var readOnlyWakeKeys: [DependencyMetadataKey: WeakContext] = [:]

    private struct WeakContext {
        weak var context: AnyContext?
    }

    // Per-model-type cache of private (non-exhaustively-tracked) key paths.
    // Keyed by `ObjectIdentifier(M.self)`, values are the LOCAL (non-root-relative)
    // WritableKeyPaths for properties declared `private` or `fileprivate` in that model type.
    // Built lazily on first `didModify` for each model type by traversing one instance;
    // since visibility is type-level, the result is the same for all instances of the type.
    var privatePathsByType: [ObjectIdentifier: Set<AnyKeyPath>] = [:]
    // Same, for properties marked `@ModelExcluded` with `.exhaustivity`. Filled by the same traversal.
    var excludedPathsByType: [ObjectIdentifier: Set<AnyKeyPath>] = [:]

    /// Test-side `excluding:` / `including:` overrides, outermost scope first. Guarded by `lock`.
    /// Set before activation (writes during `onActivate` honour them) and changed by
    /// `withExhaustivity(excluding:including:)` blocks.
    var exclusionLayers: [ExclusionLayer] = []

    // MARK: - Wait state machine (reactive expect/settle)
    //
    // At most one wait is active at a time per TestAccess — expect/settle/require
    // are sequential within a test body. The wait state lives directly on
    // TestAccess so that `didModify`, `didSend`, and probe-call paths (which
    // all funnel through here) can update it without going through any
    // subscription layer.

    // MARK: - Pending expect/require (register-and-wait)
    //
    // Each in-flight `awaitPredicate` call registers a `PendingExpect`
    // here. On every `_noteActivity()` we iterate the list and evaluate
    // each predicate INLINE under the same lock that bumps activity —
    // no race window, no per-wait timer, no re-park loop. Predicates
    // that pass have their continuations resumed (outside the lock).
    //
    // A single in-flight expect is the common case (sequential awaits in
    // a test body). Concurrent expects (via `async let` or task groups)
    // are NOT currently supported — the code accepts a list for future
    // extension, but the first concurrent caller hits a precondition.
    // The list-based design lets us add concurrent support later without
    // changing the API.

    final class PendingExpect: @unchecked Sendable {
        let id: UInt64
        /// Runs on every `_noteActivity()` under TestAccess.lock; the entry wakes when it
        /// returns true. Contract: cheap, reentrant-safe, must not write the model.
        let evaluate: @Sendable () -> Bool
        let continuation: CheckedContinuation<PredicateOutcome, Never>
        /// Cancels the GlobalTickScheduler entry that fires at the deadline. Called at every
        /// removal site, so a resolved entry leaves no live timer. (A stale fire is safe: it
        /// finds the entry gone.)
        let cancelDeadline: @Sendable () -> Void

        init(
            id: UInt64,
            evaluate: @escaping @Sendable () -> Bool,
            continuation: CheckedContinuation<PredicateOutcome, Never>,
            cancelDeadline: @escaping @Sendable () -> Void
        ) {
            self.id = id
            self.evaluate = evaluate
            self.continuation = continuation
            self.cancelDeadline = cancelDeadline
        }
    }

    enum PredicateOutcome: Sendable {
        case passed
        case timeout
        case cancelled
    }

    var _pendingExpects: [PendingExpect] = []
    var _nextPendingExpectId: UInt64 = 0

    /// Same-thread re-entrancy guard for `_noteActivity`'s evaluation loop (see the
    /// comment there). Both guarded by `lock` — it's recursive, so only the thread
    /// currently inside `_noteActivity` can ever observe `_isNotingActivity == true`.
    private var _isNotingActivity = false
    private var _noteActivityRerun = false


    // Captures a single state transition: how to apply it to a Root snapshot, and how to
    // describe it for exhaustion-failure messages.
    //
    // In transitions mode, each property write creates a new ValueUpdate entry appended
    // to a FIFO queue. The queue preserves all intermediate transitions (e.g. false → true,
    // true → false) rather than collapsing them into a single last-write-wins entry.
    struct ValueUpdate {
        var apply: (inout Root) -> Void
        var debugInfo: () -> String
        /// Which exhaustivity category this update belongs to. Defaults to `.state` for
        /// regular property writes; `.local` for `node.local` writes; `.environment` for `node.environment` writes.
        var area: _ExhaustivityBits
        var fromDescription: (() -> String)?
        var toDescription: (() -> String)?
        /// The typed `to` value stored as Any, for use in willAccess during history evaluation.
        var rawValue: Any
        /// The `threadLocals.currentTransactionID` captured when this entry was written.
        /// Non-zero means the write occurred inside a `node.transaction { }`. Used to coalesce
        /// multiple writes to the same path within one transaction into a single FIFO entry.
        var transactionID: UInt = 0
        /// The value this write replaced (the previous entry's `rawValue`, or the `lastState`
        /// value for the first write since the last assertion). `nil` when unknown (context /
        /// preference storage). Lets exhaustivity tell a write that changed nothing from one
        /// that did, for properties whose type is not `Equatable` and so reach here even when
        /// the value is unchanged.
        var fromValue: Any?
    }

    /// Whether two recorded values are the same as far as a test can tell: no visible
    /// difference once child identities are included. Compared with `customDump`'s diff
    /// rather than `==` so it also covers non-`Equatable` values, and so a child replaced
    /// by a new instance with equal fields (same data, new `ModelID`) still counts as a
    /// change. Same lens the assert loop uses to compare against `lastState`.
    static func _valuesMatch(_ lhs: Any, _ rhs: Any) -> Bool {
        threadLocals.withValue(true, at: \.isApplyingSnapshot) {
            threadLocals.withValue(true, at: \.includeChildrenInMirror) {
                threadLocals.withValue(true, at: \.includeImplicitIDInMirror) {
                    diff(lhs, rhs) == nil
                }
            }
        }
    }

    /// The unasserted writes worth reporting. A write that left the value as it was is not
    /// a modification (the observation side already skips an `Equatable` property's equal
    /// writes). Without `.transitions` the net effect per path counts, so a property that
    /// went `[:]` → `[a: 1]` → `[:]` is unchanged; with `.transitions` the sequence is the
    /// assertion, so a round trip keeps both entries (equal writes were never queued, see
    /// `didModify`).
    ///
    /// Only paths in `areas` are considered: the comparison `customDump`s both values, so it
    /// is skipped for an area whose findings nobody will see.
    func _reportableUpdates(_ updates: [PartialKeyPath<Root>: [ValueUpdate]], in areas: _ExhaustivityBits) -> [ValueUpdate] {
        let isTransitions = lock { exhaustivity.contains(.transitions) }
        var result: [ValueUpdate] = []
        for entries in updates.values {
            guard let area = entries.first?.area, areas.contains(area) else { continue }
            if !isTransitions, let first = entries.first, let last = entries.last,
               first.area == .state, let from = first.fromValue, Self._valuesMatch(from, last.rawValue) {
                continue
            }
            result += entries
        }
        return result
    }

    struct Event {
        var event: Any
        var context: AnyContext
        /// The phase the event was sent in; only recorded under the exhaustivity audit.
        var auditEpoch: ExhaustivityAudit.Epoch?
        /// The activation the event was sent from; only recorded under the exhaustivity audit.
        var auditOrigin: ExhaustivityAudit.Origin?
    }


    init(model: Root, dependencies: @escaping (inout ModelDependencies) -> Void, fileAndLine: FileAndLine, exclusionLayers: [ExclusionLayer] = [], diagnostics: _DiagnosticBits = []) {
        self.exclusionLayers = exclusionLayers
        self.diagnostics = diagnostics
        _readsAfterSettleEnabled = _RacyReads.isSupported && diagnostics.contains(.readsAfterSettle)
        _racyReadsEnabled = _RacyReads.isSupported && (diagnostics.contains(.racyReads) || _readsAfterSettleEnabled)
        auditShadow = ExhaustivityAudit.makeShadow(diagnostics: diagnostics)
        expectedState = model.frozenCopy
        lastState = model.mirrorCopy
        self.fileAndLine = fileAndLine
        context = Context(model: model, lock: LockOrder.makeLock(.tree), dependencies: dependencies, parent: nil)
        lock = context.lock

        super.init(useWeakReference: true, ownsWriteLock: true)

        // Register on the root context so ModelNode+Undo can find this TestAccess
        // (via `as? TestAccess<…>`) and propagate `didModify` notifications when
        // undo restores fire.
        context.modelAccess = self
        ExhaustivityAudit.duringActivation(auditShadow) {
            usingAccess(self) {
                // Call onActivate() directly on the context rather than traversing via activate()
                // on context.model. Context.onActivate() uses allChildren directly and invokes
                // pendingActivation for the model's own onActivate() with correct let values.
                _ = context.onActivate()
            }
        }
        // Re-initialize snapshots from the activated model.
        //
        // Child models in containers (Array, Optional, Dictionary, @ModelContainer enums)
        // receive fresh ModelIDs during activation — they are assigned by Context.childContext
        // when the hierarchy is anchored. Cursor key paths that locate elements in these
        // containers embed those fresh IDs (via ContainerCursor.id).
        //
        // If lastState/expectedState retain the pre-activation model's frozenCopy (which has
        // the *initial* unanchored ModelIDs), then:
        //   • didModify's cursor-based write to lastState silently fails (cursor.set can't
        //     find the element because element.id != cursor.id) — lastState is never updated.
        //   • isEqualIncludingIds reads last[keyPath: cursorPath] and gets the fallback value
        //     (element captured at cursor-creation time, value == 0) instead of the current
        //     value (e.g. 99) — diff is always non-nil → loop retries until the 30 s hard cap.
        //
        // Re-initializing from model.frozenCopy gives both snapshots the same
        // ModelIDs that live cursors will use, so cursor lookups find and update elements
        // correctly. `model` has .pending source with _linkedReference = context.reference,
        // so shallowCopy reads the live state (with activated ModelIDs) from the reference.
        //
        // IMPORTANT: Wrap the activated-snapshot creation and lastState assignment inside the
        // TestAccess lock. Between onActivate() and here, async tasks (e.g. forEach with
        // initial: true) may already be running on other threads, writing to the live model
        // state and calling _writeToFrozenState, which targets self.lastState.reference (R1 —
        // the pre-activation frozen copy from line 213). Without the lock, there is a race:
        //
        //   Thread B:  writes live state → _writeToFrozenState targets R1
        //   Thread A:  model.frozenCopy → creates R2 → lastState = R2  (R1's writes lost)
        //
        // With the lock, exactly one of two interleavings occurs:
        //   (a) Thread B wins the lock first: _writeToFrozenState writes to R1, releases lock.
        //       Thread A acquires lock; model.frozenCopy reads the UPDATED live state (the
        //       TestAccess lock release→acquire provides the required happens-before barrier,
        //       making Thread B's context write visible). R2 captures the correct value. ✓
        //   (b) Thread A wins the lock first: model.frozenCopy reads current live state → R2.
        //       lastState = R2. Thread A releases lock. Thread B acquires lock; reads
        //       self.lastState = R2; _writeToFrozenState writes to R2. ✓
        lock {
            let activatedSnapshot = threadLocals.withValue(true, at: \.isApplyingSnapshot) {
                model.mirrorCopy
            }
            lastState = activatedSnapshot
            expectedState = activatedSnapshot
            auditShadow?.finishActivation()
        }
    }

    // Propagate this TestAccess to all child/dependency contexts so their property
    // reads and writes are also captured during predicate evaluation.
    override var shouldPropagateToChildren: Bool { true }

    // Called when a @Model property is read (e.g. during predicate evaluation).
    // Returns a closure that, when invoked, records an Access entry for the assert loop.
    //
    // The closure is called after the read is complete (so the value is stable). It
    // builds the full root-relative keypath by composing the context's rootPaths with
    // the per-model path, and appends the Access to the active TesterAssertContext.
    //
    // Only WritableKeyPath properties participate — read-only keypaths (e.g. computed
    // properties, synthetic environment keypaths) are silently skipped.
    //
    // For dependency model context storage (no root-relative path exists), a dummy Access is
    // returned that carries a cleanup closure to clear dependencyMetadataUpdates.
    /// See `ModelAccess.acquireWriteLock` doc-comment. Wraps the writer's
    /// `Context._modify` / `Context.stateTransaction` in our `NSRecursiveLock` so
    /// readers (predicate evaluators, also holding this lock) cannot observe a new
    /// `reference.state` value before the corresponding `valueUpdates` entry has
    /// been appended.
    override func acquireWriteLock() {
        lock.lock()
    }

    override func releaseWriteLock() {
        lock.unlock()
    }

    /// Called from the prelude of every `TaskCancellable`'s body (first CPU
    /// slot after `Task { … }` was scheduled). Fires `_noteActivity` so the
    /// quiet window re-arms — combined with the `hasPendingStartTask` gate
    /// in `_fireDeadline`, this guarantees `settle()` keeps waiting through
    /// the registration→first-execution gap of any newly-spawned task.
    /// See `ModelAccess.taskBodyStarted` for the rationale.
    override func taskBodyStarted() {
        _noteActivity()
    }

    /// Hosts signal-handler runs — see `ModelAccess.signalWorkStore`. Never sealed with
    /// the model tree; cancelled (and awaited) when the test scope exits.
    let signalWork = Cancellations()
    override var signalWorkStore: Cancellations? { signalWork }

    /// Removal calls (`onSignal` final call, `onTeardown`) caused by the harness's own
    /// end-of-test teardown. They start only AFTER the exhaustion check — the test didn't
    /// trigger that removal, so its work is neither checked nor reported — and are then
    /// driven until quiet; whatever is still parked (e.g. on a frozen clock) is cancelled.
    /// `nil` = not in harness teardown.
    private let deferredRemovals = LockedValue<[@Sendable () -> Void]?>(nil)

    /// Last-seen state releases of models removed from this tree (see
    /// `ModelAccess.deferLastSeenRelease`), run by `releaseLastSeen()` once the scope's
    /// teardown is done. `nil` once released: a later removal releases at once.
    private let lastSeenReleases = LockedValue<[@Sendable () -> Void]?>([])

    override func deferLastSeenRelease(_ release: @escaping @Sendable () -> Void) -> Bool {
        lastSeenReleases.withValueInPlace { pending in
            guard pending != nil else { return false }
            pending!.append(release)
            return true
        }
    }

    /// A scope that ends without its teardown (a tester dropped mid-way) still releases.
    deinit {
        releaseLastSeen()
    }

    /// Resets every model removed during the scope to its initial values. Last step of
    /// the scope's teardown, after anything that might still read them has run.
    func releaseLastSeen() {
        let releases = lastSeenReleases.withValueInPlace { pending in
            defer { pending = nil }
            return pending ?? []
        }
        for release in releases { release() }
    }

    /// Cancels signal-handler runs still running at the end of a test and waits for it
    /// to unwind, so cleanup in a cancelled run (`defer { stop(); release() }`) has
    /// happened before `withModelTesting` returns. Evidence-based bound: stops waiting
    /// once the drive reaches quiescence — a run that ignores cancellation and parks
    /// again can't hang the test.
    func cancelSignalWorkAndAwaitUnwind(at fileAndLine: FileAndLine) async {
        let runs = signalWork.registered(of: TaskCancellable.self).compactMap(\.underlyingTask)
        signalWork.cancelAll()
        guard !runs.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for run in runs { _ = try? await run.value }
            }
            group.addTask {
                _ = await self.waitUntilSettled(cleanup: true, at: fileAndLine)
            }
            await group.next()
            group.cancelAll()
        }
    }

    func beginHarnessTeardown() {
        auditShadow?.beginTeardown()
        deferredRemovals.setValue([])
    }

    func takeDeferredRemovals() -> [@Sendable () -> Void] {
        deferredRemovals.withValue { pending in
            defer { pending = [] }
            return pending ?? []
        }
    }

    override func deferRemovalCall(_ start: @escaping @Sendable () -> Void) -> Bool {
        deferredRemovals.withValue { pending in
            guard pending != nil else { return false }
            pending!.append(start)
            return true
        }
    }

    /// Pending-start across the model tree AND hosted signal-handler runs.
    var hasPendingStartWork: Bool {
        context.hasPendingStartTask || signalWork.hasPendingStartTask
    }

    // MARK: - Runaway diagnostic (settle-timeout)

    /// Per-call-site reactive-body fire counts, keyed by source location. A
    /// registration that keeps firing right up to a settle timeout (high count,
    /// recent `lastFireNs`) is the runaway `settleDiagnostics()` names. Dedicated
    /// lock so the hot `reactiveBodyFired` path never contends the main access lock.
    private let _fireStatsLock = NSLock()
    nonisolated(unsafe) private var _fireStats: [FileAndLine: (count: Int, lastFireNs: UInt64)] = [:]

    override func reactiveBodyFired(_ fileAndLine: FileAndLine) {
        let now = _drainMonotonicNs()
        _fireStatsLock.withLock {
            var s = _fireStats[fileAndLine] ?? (count: 0, lastFireNs: 0)
            s.count += 1
            s.lastFireNs = now
            _fireStats[fileAndLine] = s
        }
    }

    /// Snapshot of per-call-site reactive fire counts, consumed by
    /// `settleDiagnostics()` to rank/flag the runaway source on a settle timeout.
    func _reactiveFireStats() -> [FileAndLine: (count: Int, lastFireNs: UInt64)] {
        _fireStatsLock.withLock { _fireStats }
    }

    // Erased executor-drain hooks (overrides must be in the class body, not an
    // extension). Implementations live in TestExecutorDrive.swift.
    override var hasTestExecutorErased: Bool { _isExecutorDriveActive }
    override func driveToStableFixpointErased() async -> Bool {
        await _driveToStableFixpointErasedImpl()
    }

    override func willAccess<M: Model, Value>(from context: Context<M>, at path: @autoclosure () -> (KeyPath<M._ModelState, Value> & Sendable)) -> (() -> Void)? {
        let path = path()
        guard let path = path as? WritableKeyPath<M._ModelState, Value> else {
            // Read-only synthetic paths (a memoized property's `[memoizeKey:]`
            // subscript) carry no Access bookkeeping, but a parked `expect`
            // still needs to wake when their value commits: a memoize commit
            // arrives from the coalesced performUpdate on the background drain
            // — no `activeAccess.didModify` ever fires for it, only the
            // context's `modifyCallbacks[path]`. Subscribe there (once per
            // (context, path)) so the commit counts as activity.
            //
            // Historically this wake wasn't needed: a dependency change left
            // the memoize entry permanently dirty, so every predicate
            // re-evaluation recomputed inline and never had to wait for the
            // performUpdate's commit. With versioned dirty tracking the cache
            // actually holds — making the commit the event a parked expect
            // must observe. See `MemoizeThrashTests`.
            registerReadOnlyPathWake(context: context, path: path)
            return nil
        }

        // Capture the modification area and storage name at the point of access (thread-locals
        // are set here but may be cleared by the time the returned closure is invoked).
        let capturedArea = threadLocals.modificationArea
        // For context/preference storage paths, storageName carries the property name
        // (e.g. "isDarkMode") captured via #function in the LocalKeys/EnvironmentKeys/PreferenceKeys declaration.
        // propertyName(from:path:) returns nil for synthetic subscript paths, so we prefer this.
        let capturedStorageName = threadLocals.storageName

        // rootPaths resolves the chain of WritableKeyPaths from Root down to this context.
        // Returns nil (empty after compactMap) only for dependency contexts not in the
        // main hierarchy — handled separately by the dependency storage branch below.
        let rootPaths = context.rootPaths.compactMap { $0 as? WritableKeyPath<Root, M> }
        let modelName = context.typeDescription

        guard let assertContext else {
            if _racyReadsEnabled { _noteRacyCandidateRead(context: context, path: path) }
            return nil
        }

        // The audit's scope measurement: this predicate asserts on `context`, unless the read
        // only navigates to a child model or a container of models.
        if let auditShadow, !(Value.self is any ModelContainer.Type) {
            auditShadow.noteAssertedRead(context)
        }

        // Compose Root→M path with M._modelState→Value path to get Root→Value path.
        // Guard: _EmptyModelState models (no tracked vars) have _modelStateKeyPath defaulting to
        // fatalError() — the macro only generates it when tracked vars exist. Calling it on an
        // empty-state model (e.g. one that uses context storage but has no var properties) would
        // crash. Treat those models as if rootPaths is empty so storage/preference accesses fall
        // through to the dependency-storage early-return below.
        let mStatePath: WritableKeyPath<M, Value>?
        let fullPaths: [WritableKeyPath<Root, Value>]
        if M._ModelState.self == _EmptyModelState.self {
            mStatePath = nil
            fullPaths = []
        } else {
            let ms = M._modelStateKeyPath.appending(path: path)
            mStatePath = ms
            fullPaths = rootPaths.map { $0.appending(path: ms) }
        }

        // Build the display name for failure messages: "context.isDarkMode" / "preference.totalCount"
        // or plain "propertyName" for regular @Model state properties.
        let resolvedStorageName: String?
        if let sn = capturedStorageName {
            let pfx = capturedArea == .preference ? "preference" : capturedArea == .local ? "local" : capturedArea == .environment ? "environment" : nil
            resolvedStorageName = pfx.map { "\($0).\(sn)" } ?? sn
        } else {
            resolvedStorageName = nil  // falls back to propertyName(from:path:) below
        }

        // Dependency model context/preference storage: no root-relative path exists (the context
        // lives in dependencyContexts, not children). Return a dummy Access whose additionalCleanup
        // clears the corresponding dependency updates entry when asserted.
        if fullPaths.isEmpty, (capturedArea == .local || capturedArea == .environment || capturedArea == .preference) {
            let key = DependencyMetadataKey(contextID: ObjectIdentifier(context), path: path)
            let area = capturedArea
            return { [weak self] in
                guard let self else { return }
                let cleanup: () -> Void = { [weak self] in
                    self?.auditShadow?.consumeDependency(key: key, preference: area == .preference)
                    _ = self?.lock {
                        if area == .preference {
                            self?.dependencyPreferenceUpdates.removeValue(forKey: key)
                        } else {
                            self?.dependencyMetadataUpdates.removeValue(forKey: key)  // covers .local and .environment
                        }
                    }
                }
                // Use _modelSeed directly (.live source) to read the current value and property name.
                // .live source reads from _stateHolder without triggering trackedRead, so
                // there is no infinite recursion risk. Storage paths have fatalError() getters;
                // use thread-local pre-computed values set by willAccessStorage/willAccessPreferenceValue.
                let capturedValue: Value
                if area == .preference, let pre = threadLocals.precomputedPreferenceValue, let typed = pre as? Value {
                    capturedValue = frozenCopy(typed)
                } else if let pre = threadLocals.precomputedStorageValue, let typed = pre as? Value {
                    capturedValue = frozenCopy(typed)
                } else {
                    capturedValue = frozenCopy(context._modelSeed[keyPath: M._modelStateKeyPath][keyPath: path])
                }
                let capturedPropertyName = resolvedStorageName ?? mStatePath.flatMap { propertyName(from: context._modelSeed, path: $0) }
                assertContext.accesses.append(.init(
                    path: \Root.self,
                    modelName: modelName,
                    propertyName: capturedPropertyName,
                    value: { String(customDumping: capturedValue) },
                    capturedValue: { capturedValue },
                    apply: { _ in },
                    additionalCleanup: cleanup,
                    skipEqualityCheck: true
                ))
            }
        }

        let isPreference = capturedArea.map { $0.contains(.preference) } ?? false
        // Context and preference storage values live in AnyContext.contextStorage, not in the @Model
        // struct fields. Writing them back to a frozen copy (no live context) is a silent no-op, so
        // the isEqualIncludingIds round-trip check would always fail. Skip it for these accesses.
        let isContextOrPreferenceStorage = capturedArea.map { $0.contains(.local) || $0.contains(.environment) || $0.contains(.preference) } ?? false
        // Model-typed properties (e.g. TestHelper.summary: SummaryFeature) carry a generation counter
        // that increments on every child write. Comparing the full struct value in isEqualIncludingIds
        // causes a false "not settled" result whenever a child property changes. Child accesses
        // (e.g. SummaryFeature.destination) are always recorded alongside and check the leaf with IDs.
        let isModelTypeValue = Value.self is any Model.Type
        // ModelContainer-typed properties (Optional<M>, @ModelContainer enum cases) use ContainerCursor
        // key paths that are only safe on the live hierarchy. Reading them on a frozenCopy snapshot
        // crashes because frozenCopy transforms model identity and the cursor's identity key no longer
        // matches. Leaf accesses within the container are recorded separately and provide the same
        // in-flight detection guarantee.
        let isContainerTypeValue = Value.self is any ModelContainer.Type

        // Transitions mode: when there are queued (unasserted) writes for this path,
        // set a thread-local override so the Context subscript yields the front-of-queue
        // historical value instead of the live model value. This ensures the predicate
        // evaluates against transitions in FIFO order rather than the latest live value.
        //
        // When the queue is empty, no override is needed — the live model value matches
        // the expected value (no unasserted writes). We must NOT fall back to reading
        // expectedState[keyPath:] because deep paths through container types (Optional<Child>,
        // array elements) use cursor keypaths whose getters force-unwrap and crash on stale
        // snapshot copies.
        //
        // Skip model-typed and container-typed values: the override yields a frozen copy,
        // and chained access through frozen model instances (e.g. .dependency.value) would
        // hit unanchored model nodes. Leaf properties within containers get their own FIFO
        // entries and overrides.
        if !isContextOrPreferenceStorage, !fullPaths.isEmpty, !isModelTypeValue, !isContainerTypeValue {
            let overrideValue: Value? = self.lock {
                guard self.exhaustivity.contains(.transitions),
                      let front = self.valueUpdates[fullPaths[0]]?.first,
                      let typed = front.rawValue as? Value else {
                    return nil
                }
                return typed
            }
            if let overrideValue {
                threadLocals.transitionOverrideValue = overrideValue
            }
        }

        return {
            // Consume the transition override from the thread-local. When called from the
            // Context subscript path, the Context already yielded this value to the predicate.
            // When called from willAccessStorage/willAccessPreference paths (which don't go
            // through the Context subscript), this clears a stale override.
            let overrideConsumed = threadLocals.transitionOverrideValue
            threadLocals.transitionOverrideValue = nil

            let value: Value
            // For preference paths, use the pre-computed aggregated value if available.
            // willAccessPreferenceValue sets threadLocals.precomputedPreferenceValue before
            // invoking this closure so we don't re-read via context[path] — which
            // re-enters preferenceValue under a lock and causes lock-ordering deadlocks.
            // For context/preference storage paths, use precomputedStorageValue since
            // the _metadata/_preference stub subscripts have fatalError() getters.
            if isPreference, let precomputed = threadLocals.precomputedPreferenceValue, let typed = precomputed as? Value {
                value = frozenCopy(typed)
            } else if isContextOrPreferenceStorage, let precomputed = threadLocals.precomputedStorageValue, let typed = precomputed as? Value {
                value = frozenCopy(typed)
            } else if overrideConsumed != nil, let typed = overrideConsumed as? Value {
                // Transitions mode: use the same override value that was yielded to the predicate.
                // Guard with != nil first to avoid the Swift gotcha where `nil as? T`
                // succeeds when T is an Optional type (producing .some(nil)).
                value = typed
            } else {
                // Use _modelSeed directly (.live source): reads from _stateHolder without
                // triggering trackedRead, so there is no infinite recursion risk.
                value = frozenCopy(context._modelSeed[keyPath: M._modelStateKeyPath][keyPath: path])
            }
            let resolvedPropertyName = resolvedStorageName ?? mStatePath.flatMap { propertyName(from: context._modelSeed, path: $0) }
            for fullPath in fullPaths {
                assertContext.accesses.append(.init(
                    path: fullPath,
                    modelName: modelName,
                    propertyName: resolvedPropertyName,
                    value: { String(customDumping: value) },
                    capturedValue: { value },
                    apply: { $0[keyPath: fullPath] = value },
                    skipEqualityCheck: isContextOrPreferenceStorage,
                    isModelTypeValue: isModelTypeValue,
                    isContainerTypeValue: isContainerTypeValue
                ))
            }
        }
    }

    // Called when a @Model property is written (via Context._modify / invokeDidModify).
    // Returns a closure that records the change into valueUpdates and updates lastState.
    //
    // The returned closure is run outside the model lock (post-lock callback). It
    // stores a ValueUpdate for each root-relative path so the exhaustion check can
    // later detect unasserted changes, and immediately applies the new value to lastState
    // so the assert loop can compare settled values.
    //
    // Only WritableKeyPath properties participate — the same guard as willAccess.
    //
    // For dependency model context storage (no root-relative path exists), the update is stored
    // in dependencyMetadataUpdates instead of valueUpdates.
    //
    // IMPORTANT: rootPaths is computed inside the returned closure (i.e. post-lock), NOT here
    // in the method body. Computing it here while the model's context lock is held causes a
    // lock-ordering deadlock on Linux:
    //   – rootPaths walks up to the parent, acquiring parent.lock while child.lock is held
    //     (child → parent order).
    //   – onAnyModification's withModificationActiveCount holds parent.lock and then iterates
    //     children, acquiring child.lock (parent → child order).
    // Running the closure after lock.unlock() in Context._modify/transaction breaks the cycle.
    override func willAccessWithoutHandleAccess<M: Model, Value>(from context: Context<M>, at path: KeyPath<M._ModelState, Value>) {
        guard _racyReadsEnabled, let path = path as? WritableKeyPath<M._ModelState, Value> else { return }
        _noteRacyCandidateRead(context: context, path: path)
    }

    override func didModifyWithoutHandleAccess<M: Model, Value>(from context: Context<M>, at path: KeyPath<M._ModelState, Value>) {
        guard _racyReadsEnabled, let path = path as? WritableKeyPath<M._ModelState, Value> else { return }
        _noteRacyWrite(context: context, path: path)
    }

    override func modelTaskCreated() {
        guard _racyReadsEnabled else { return }
        _noteRacyModelWorkStarted()
    }

    override func didModify<M: Model, Value>(from context: Context<M>, at path: @autoclosure () -> (KeyPath<M._ModelState, Value> & Sendable)) -> (() -> Void)? {
        let path = path()
        guard let path = path as? WritableKeyPath<M._ModelState, Value> else { return nil }
        if _racyReadsEnabled { _noteRacyWrite(context: context, path: path) }

        // Capture thread-locals here (at call time, while still inside the model lock scope).
        // They may change on other threads by the time the returned closure is invoked.
        let area = threadLocals.modificationArea ?? .state
        // For context/preference storage, storageName carries the property name captured via
        // #function in the LocalKeys/EnvironmentKeys/PreferenceKeys declaration (e.g. "isDarkMode").
        // Fall back to propertyName(from:path:) for regular @Model properties.
        let storageName = threadLocals.storageName
        // Which storage key this is, and what it declares with `excluded:`.
        let storageExclusion = threadLocals.storageExclusion
        // Capture the transaction ID so the post-lock closure can coalesce multiple writes
        // to the same path within a single transaction into one valueUpdates entry.
        // Zero means outside any transaction — never coalesce.
        let capturedTxID: UInt = threadLocals.postTransactions != nil ? threadLocals.currentTransactionID : 0
        // Capture thread-locals for storage value reading (set by willAccessStorage/didModifyStorage
        // before invoking this callback). The _metadata/_preference stub subscripts have fatalError()
        // getters; this pre-computed value is used instead.
        let precomputedStorage: Any? = threadLocals.precomputedStorageValue
        let precomputedPreference: Any? = threadLocals.precomputedPreferenceValue

        // Capture a monotonically-increasing sequence number for this modification.
        // AnyContext.didModify() (which increments _modificationCount) is called immediately
        // before `Context.finishWrite` captures this callback, so modificationCount already reflects this write.
        // The post-lock closure uses mySeqNum — under the TestAccess lock — to reject stale
        // writes: if a LATER modification (higher seqNum) has already written lastState for
        // this (context, path) pair, this earlier closure's write is silently discarded.
        //
        // NOTE: rootPaths CANNOT be captured here — see the deadlock comment above.
        // NOTE: context.modificationCount acquires context.lock (NSRecursiveLock); safe here
        //       because NSRecursiveLock supports re-entrant acquisition on the same thread.
        let mySeqNum = context.modificationCount
        let contextPathKey = DependencyMetadataKey(contextID: ObjectIdentifier(context), path: path)

        return { [weak self] in
            guard let self else { return }

            // rootPaths is computed here, OUTSIDE the model lock, to avoid the deadlock
            // described above. The model hierarchy is stable at this point (no lock needed
            // to safely read the parent-child structure for an active context).
            let rootPaths = context.rootPaths.compactMap { $0 as? WritableKeyPath<Root, M> }
            let auditInfo = self.auditShadow?.describe(context)

            // Compose Root→M path with M._modelState→Value path to get Root→Value path.
            // Guard: _EmptyModelState models have _modelStateKeyPath defaulting to fatalError();
            // treat them as if rootPaths is empty (same storage early-return path as below).
            let mStatePath: WritableKeyPath<M, Value>?
            let fullPaths: [WritableKeyPath<Root, Value>]
            if M._ModelState.self == _EmptyModelState.self {
                mStatePath = nil
                fullPaths = []
            } else {
                let ms = M._modelStateKeyPath.appending(path: path)
                mStatePath = ms
                fullPaths = rootPaths.map { $0.appending(path: ms) }
            }

            // Dependency model context/preference storage: no root-relative path exists. Track the
            // update separately so checkExhaustion can report it if not asserted.
            if fullPaths.isEmpty, (area == .local || area == .environment || area == .preference) {
                let key = DependencyMetadataKey(contextID: ObjectIdentifier(context), path: path)
                let name = storageName ?? mStatePath.flatMap { propertyName(from: context._modelSeed, path: $0) }
                let prefix = area == .preference ? "preference" : area == .environment ? "environment" : "local"
                let value: Value
                if area == .preference, let pre = precomputedPreference, let typed = pre as? Value {
                    value = frozenCopy(typed)
                } else if let pre = precomputedStorage, let typed = pre as? Value {
                    value = frozenCopy(typed)
                } else {
                    value = frozenCopy(context._modelSeed[keyPath: M._modelStateKeyPath][keyPath: path])
                }
                let excludedBy = self.storageExclusionSource(storageExclusion)
                self.lock {
                    guard self.claimWrite(key, seqNum: mySeqNum, context: context) else { return }
                    if let audit = self.auditShadow, let auditInfo {
                        audit.recordDependency(key: key, area: area, model: String(describing: M.self), property: "\(prefix).\(name ?? "UNKNOWN")", info: auditInfo, excluded: excludedBy, value: value as Any)
                    }
                    // `excluded:` on the key, or a test-side `excluding:`: never reported.
                    if excludedBy != nil { return }
                    let update = ValueUpdate(
                        apply: { _ in },  // dependency storage not in Root snapshot
                        debugInfo: { "\(String(describing: M.self)).\(prefix).\(name ?? "UNKNOWN") == \(String(customDumping: value))" },
                        area: area,
                        rawValue: value as Any
                    )
                    if area == .preference {
                        self.dependencyPreferenceUpdates[key] = update
                    } else {
                        self.dependencyMetadataUpdates[key] = update  // covers .local and .environment
                    }
                }
                return
            }

            // Private properties are excluded from exhaustivity tracking: they cannot be
            // observed from test code (no public getter), so requiring tests to assert them
            // would produce false failures. We still update `lastState` so the settlement
            // check (isEqualIncludingIds) works correctly when the test reads a private
            // property via @testable import.
            //
            // fullPaths is non-empty here, which means mStatePath is non-nil (empty-state
            // models always produce empty fullPaths and are handled by the early return above).
            guard let mStatePath else { return }
            let isPrivate = self.isPrivatePath(mStatePath, in: context._modelSeed)
            // `@ModelExcluded(.exhaustivity)`, a storage key's `excluded:` or a test-side
            // `excluding:` (which an `including:` can undo): never reported, still audited.
            let excludedBy: ExhaustivityExclusionSource?
            if isPrivate {
                excludedBy = nil
            } else if area == .state {
                excludedBy = self.stateExclusionSource(statePath: path, mStatePath: mStatePath, context: context)
            } else {
                excludedBy = self.storageExclusionSource(storageExclusion)
            }

            let name = storageName ?? propertyName(from: context._modelSeed, path: mStatePath)
            let prefix: String? = area == .preference ? "preference" : area == .local ? "local" : area == .environment ? "environment" : nil
            let value: Value
            if area == .preference, let pre = precomputedPreference, let typed = pre as? Value {
                value = frozenCopy(typed)
            } else if area == .local || area == .environment, let pre = precomputedStorage, let typed = pre as? Value {
                value = frozenCopy(typed)
            } else {
                value = frozenCopy(context._modelSeed[keyPath: M._modelStateKeyPath][keyPath: path])
            }
            self.lock {
                guard self.claimWrite(contextPathKey, seqNum: mySeqNum, context: context) else { return }
                for (rootPath, fullPath) in zip(rootPaths, fullPaths) {
                    // Private properties are not tracked for exhaustivity: tests cannot observe
                    // them from outside the declaring type, so requiring assertions would produce
                    // false failures. We still update lastState so the settlement check
                    // (isEqualIncludingIds) works correctly when a test reads a private
                    // property via @testable import.
                    if let excludedBy, let audit = self.auditShadow, let auditInfo {
                        // Never reported, but the audit still sees the write (flagged with what
                        // excluded it) so the effect of an exclusion stays measurable.
                        let isStoragePath = area == .local || area == .environment || area == .preference
                        audit.recordWrite(
                            path: fullPath, area: area, model: String(describing: M.self),
                            property: prefix.map { "\($0).\(name ?? "UNKNOWN")" } ?? (name ?? "UNKNOWN"),
                            info: auditInfo, excluded: excludedBy,
                            original: isStoragePath ? nil : threadLocals.withValue(true, at: \.isApplyingSnapshot) { self.lastState[keyPath: fullPath] as Any? },
                            value: value as Any, transactionID: capturedTxID
                        )
                    }
                    if isPrivate || excludedBy != nil {
                        // Storage/preference keypaths have fatalError() getters; Swift's WritableKeyPath
                        // write ABI calls the getter first (synthesized _modify). Skip the write —
                        // the value lives in contextStorage, not in the _ModelState snapshot.
                        if area != .local && area != .environment && area != .preference {
                            // Write directly to the frozen Reference's state, bypassing the composed
                            // WritableKeyPath + nonmutating-setter chain that silently no-ops on Linux.
                            self.lastState[keyPath: rootPath]._context._$modelContext._source._writeToFrozenState(path, mirrorCopy(value))
                        }
                        continue
                    }

                    let isStoragePath = area == .local || area == .environment || area == .preference
                    if let audit = self.auditShadow, let auditInfo {
                        audit.recordWrite(
                            path: fullPath, area: area, model: String(describing: M.self),
                            property: prefix.map { "\($0).\(name ?? "UNKNOWN")" } ?? (name ?? "UNKNOWN"),
                            info: auditInfo,
                            original: isStoragePath ? nil : threadLocals.withValue(true, at: \.isApplyingSnapshot) { self.lastState[keyPath: fullPath] as Any? },
                            value: value as Any, transactionID: capturedTxID
                        )
                    }

                    // Transaction coalescing: if the last entry for this path was written
                    // during the same transaction, replace it rather than appending. This
                    // ensures one transaction = one FIFO entry, matching Observed/memoize
                    // behaviour where a transaction also produces a single update notification.
                    let isTransactionReplacement = capturedTxID != 0
                        && self.valueUpdates[fullPath]?.last?.transactionID == capturedTxID
                    // When nothing reads this path's write history — its area isn't checked
                    // for exhaustivity, transitions aren't matched, and skipped assertions
                    // aren't shown — keep only the latest write instead of every one. A model
                    // that writes in a loop (a timer loop on an `ImmediateClock`) otherwise
                    // grows this queue without bound between assertions.
                    let keepsLatestOnly = !self.exhaustivity.contains(area)
                        && !self.exhaustivity.contains(.transitions)
                        && !self.showSkippedAssertions
                        && !(self.valueUpdates[fullPath]?.isEmpty ?? true)

                    // The "from" description:
                    //   • When replacing: keep the original first-write "from" so the transition
                    //     arrow reads "original → final" rather than "intermediate → final".
                    //   • When appending after an existing entry: chain from its "to".
                    //   • First write to this path: capture current lastState.
                    let capturedFrom: (() -> String)?
                    var fromValue: Any?
                    if isTransactionReplacement || keepsLatestOnly {
                        capturedFrom = self.valueUpdates[fullPath]!.last!.fromDescription
                        fromValue = self.valueUpdates[fullPath]!.last!.fromValue
                    } else if let lastEntry = self.valueUpdates[fullPath]?.last,
                              let lastTo = lastEntry.toDescription {
                        // Subsequent write: "from" is the previous entry's "to"
                        capturedFrom = lastTo
                        fromValue = lastEntry.rawValue
                    } else if area == .local || area == .environment || area == .preference {
                        // Storage/preference paths: values live in AnyContext.contextStorage, not in
                        // the _ModelState struct. The _metadata/_preference getter stubs call fatalError(),
                        // so reading lastState[keyPath: fullPath] would crash. Skip the "from" capture —
                        // the message will show "== newValue" instead of "oldValue → newValue".
                        capturedFrom = nil
                    } else {
                        // First write to this path since last assert: capture lastState.
                        // We use lastState rather than expectedState because deep paths through
                        // container types (Optional<Child>, array elements) use keypaths whose
                        // get closures force-unwrap — expectedState may have a nil/stale container
                        // while lastState is always kept in sync with the live model structure.
                        let capturedOriginal: Value = threadLocals.withValue(true, at: \.isApplyingSnapshot) {
                            self.lastState[keyPath: fullPath]
                        }
                        capturedFrom = {
                            threadLocals.withValue(true, at: \.includeImplicitIDInMirror) {
                                String(customDumping: capturedOriginal)
                            }
                        }
                        fromValue = capturedOriginal
                    }

                    // `.transitions` asserts the sequence of changes, so a write that left the
                    // value as it was is not a transition: don't queue it (and drop a
                    // transaction's entry whose net effect is nothing). Without `.transitions`
                    // the net-effect check at report time covers this, off the write path.
                    if !isStoragePath, self.exhaustivity.contains(.transitions), let fromValue,
                       Self._valuesMatch(fromValue, value) {
                        if isTransactionReplacement {
                            self.valueUpdates[fullPath]!.removeLast()
                            if self.valueUpdates[fullPath]!.isEmpty { self.valueUpdates[fullPath] = nil }
                        }
                        self.lastState[keyPath: rootPath]._context._$modelContext._source._writeToFrozenState(path, mirrorCopy(value))
                        continue
                    }

                    let toDesc: () -> String = {
                        threadLocals.withValue(true, at: \.includeImplicitIDInMirror) {
                            String(customDumping: value)
                        }
                    }

                    // Storage/preference keypaths have fatalError() getters; Swift's WritableKeyPath
                    // write ABI calls the getter first. Use a no-op apply — the value lives in
                    // contextStorage, not in the _ModelState snapshot used by isEqualIncludingIds.
                    let entry = ValueUpdate(
                        apply: isStoragePath ? { _ in } : { $0[keyPath: fullPath] = value },
                        debugInfo: {
                            let prop = prefix.map { "\($0).\(name ?? "UNKNOWN")" } ?? (name ?? "UNKNOWN")
                            let label = "\(String(describing: M.self)).\(prop)"
                            if let from = capturedFrom {
                                return "\(label): \(from()) → \(toDesc())"
                            } else {
                                return "\(label) == \(toDesc())"
                            }
                        },
                        area: area,
                        fromDescription: capturedFrom,
                        toDescription: toDesc,
                        rawValue: value as Any,
                        transactionID: capturedTxID,
                        fromValue: fromValue
                    )
                    if isTransactionReplacement || keepsLatestOnly {
                        self.valueUpdates[fullPath]![self.valueUpdates[fullPath]!.count - 1] = entry
                    } else {
                        self.valueUpdates[fullPath, default: []].append(entry)
                    }

                    // Storage/preference keypaths have fatalError() getters; Swift's WritableKeyPath
                    // write ABI calls the getter first (synthesized _modify). Skip the write —
                    // the value lives in contextStorage, not in the _ModelState snapshot.
                    if !isStoragePath {
                        // Write directly to the frozen Reference's state, bypassing the composed
                        // WritableKeyPath + nonmutating-setter chain that silently no-ops on Linux.
                        self.lastState[keyPath: rootPath]._context._$modelContext._source._writeToFrozenState(path, mirrorCopy(value))
                    }
                }
            }
            // Notify any active wait: this write counts as activity. Lives at the
            // end of the post-lock closure so the wait observer sees the fully-
            // committed lastState (matches what predicate re-evaluation will read).
            self._noteActivity()
        }
    }

    override func didSend<M: Model, Event>(event: Event, from context: Context<M>) {
        lock {
            events.append(.init(event: event, context: context, auditEpoch: auditShadow?.currentEpochValue(), auditOrigin: auditShadow == nil ? nil : ExhaustivityAudit.activationOrigin))
        }
        // Notify any active wait: event arrival counts as activity (a predicate
        // waiting on `model.didSend(...)` can now re-evaluate).
        _noteActivity()
    }

    // MARK: - Wait state machine implementation

    /// Notify any active wait that activity has occurred (model write, event
    /// send, probe call). Evaluates every pending predicate INLINE under the
    /// same lock that ordered the activity; predicates that now pass have
    /// their continuations resumed (outside the lock).
    ///
    /// Thread-safety: callable from any thread. Wakes continuations OUTSIDE
    /// the lock so resumed Tasks can call back into `awaitPredicate` without re-entering.
    /// Monotonic-ns of the most recent model activity (write / event / probe /
    /// task-body-start) seen by `_noteActivity`. The executor-drain grace window
    /// debounces against this (and the executor's last enqueue), so any activity
    /// — including a clock-suspended task's resume-and-write — resets the grace,
    /// keeping a wait from declaring quiescence while work is still in flight.
    var _lastActivityNs: UInt64 = 0

    /// Locked read of `_lastActivityNs` for readers outside the `_noteActivity`
    /// write path (the executor-drive fixpoint loop). Writes happen under `lock`;
    /// reading the plain `var` without it is a data race even though the value is
    /// a single aligned word.
    var _lastActivityNsLocked: UInt64 { lock { _lastActivityNs } }

    /// Most recent progress signal from ANY of this test's work conduits: model
    /// activity (writes / events / probes / task starts via `_noteActivity`),
    /// the per-context main observation queue, and the per-test background
    /// (`Observed`) queue — the same conduits the executor drive's fixpoint
    /// check waits on. Feeds the `.modelTesting` trait cap's inactivity
    /// watchdog alongside executor activity, so a test that is demonstrably
    /// progressing through a starved main-thread drain is not declared
    /// inactive; only a test where NOTHING moves for a full window trips the
    /// cap.
    var _progressNs: UInt64 {
        max(
            _lastActivityNsLocked,
            max(context.mainCallQueue.lastProgressNs, backgroundCall.lastProgressNs)
        )
    }

    func _noteActivity() {
        _noteActivity(isModelActivity: true)
    }

    /// Re-evaluates the pending `expect` predicates WITHOUT recording model activity.
    ///
    /// For the executor drive's own polling (`_startExecutorDrive`): re-checking a
    /// predicate is not progress. Stamping it as activity made every polling pass look
    /// like the test was working, which kept the trait cap's inactivity watchdog (fed by
    /// `_progressNs`) from ever firing on an `expect` that waited forever.
    func _reevaluatePendingPredicates() {
        _noteActivity(isModelActivity: false)
    }

    private func _noteActivity(isModelActivity: Bool) {
        var wakes: [CheckedContinuation<PredicateOutcome, Never>] = []
        lock {
            if isModelActivity { _lastActivityNs = monotonicNanoseconds() }

            // Same-thread re-entrancy guard. `evaluate()` below runs user predicates
            // under the (recursive) lock, and a predicate READ can synchronously fire
            // observation machinery that re-enters `_noteActivity` on this thread —
            // e.g. reading a dirty memoized value on the AccessCollector path runs
            // `entry.onUpdate` inline, whose sentinel notification fires a
            // `registerReadOnlyPathWake` wake. If that inner call mutated
            // `_pendingExpects` mid-iteration, the outer loop's saved indices would
            // go stale (`remove(at:)` trap, or silent wrong-entry removal). The
            // inner call just records that state may have changed and returns; the
            // outer call restarts its evaluation pass, so the inner activity's
            // effects are still fully evaluated. Terminates because a re-entrant
            // notification implies a recompute that settles (a clean cache fires no
            // further wakes) — predicates themselves must not write (see the
            // evaluator contract on `awaitPredicate`).
            if _isNotingActivity {
                _noteActivityRerun = true
                return
            }
            _isNotingActivity = true
            defer { _isNotingActivity = false }

            repeat {
                _noteActivityRerun = false
                _evaluatePendingPredicates(wakes: &wakes)
            } while _noteActivityRerun
        }
        // Resume outside the lock — resumed Tasks may synchronously call
        // back into `awaitPredicate`, which would re-acquire the lock.
        // Order doesn't matter — each continuation is unique.
        for cont in wakes {
            cont.resume(returning: .passed)
        }
    }

    /// One evaluation pass over `_pendingExpects`. Must be called under `lock`
    /// with `_isNotingActivity` set (only `_noteActivity` calls this).
    private func _evaluatePendingPredicates(wakes: inout [CheckedContinuation<PredicateOutcome, Never>]) {
        // Iterate in reverse so removals don't shift indices we haven't
        // visited yet.
        for i in (0..<_pendingExpects.count).reversed() {
            let pending = _pendingExpects[i]
            guard pending.evaluate() else { continue }
            pending.cancelDeadline()
            wakes.append(pending.continuation)
            _pendingExpects.remove(at: i)
        }
    }

    // MARK: - awaitPredicate

    /// Register a predicate and wait until it passes, the deadline
    /// elapses, or the Task is cancelled.
    ///
    /// `evaluate` is called:
    /// - **Initially** on the caller's thread, INSIDE TestAccess.lock,
    ///   before parking. If it returns true, we resolve immediately
    ///   without parking — same eval cost as the OLD design's first
    ///   loop iteration.
    /// - **Subsequently** on writer threads from `_noteActivity`, INSIDE
    ///   TestAccess.lock. Predicates that now pass have their callers
    ///   resumed with `.passed`.
    ///
    /// **Race elimination**: because eval and the pending-list updates
    /// are both inside the same lock that `_noteActivity` holds, there's
    /// no window where activity can fire between "we evaluated and it
    /// failed" and "we registered to be notified."
    ///
    /// **Evaluator contract**: must be cheap (called per activity),
    /// reentrant-safe (NSRecursiveLock), and MUST NOT write to the
    /// model. A recursive `_noteActivity` from inside an evaluation is
    /// absorbed by the re-entrancy guard (a fresh evaluation pass runs
    /// after the current one), so framework-triggered *read* side effects
    /// — e.g. a dirty memoize recompute notifying synchronously on the
    /// AccessCollector path — are safe; but a predicate that writes
    /// re-dirties state on every pass and would rerun forever.
    /// TaskLocals like `assertContext` must be wrapped inside
    /// `evaluate` by the caller — they don't propagate from caller to
    /// writer thread automatically. Pattern:
    ///
    /// ```swift
    /// await access.awaitPredicate(deadlineNs: ...) {
    ///     TesterAssertContextBase.$assertContext.withValue(context) {
    ///         usingActiveAccess(access) {
    ///             // ... evaluate predicates, return true if all pass ...
    ///         }
    ///     }
    /// }
    /// ```
    ///
    /// Returns `.passed` / `.timeout` / `.cancelled`. The deadline
    /// callback is registered with `GlobalTickScheduler`, so it fires
    /// from GCD's pool — not subject to cooperative-pool starvation.
    func awaitPredicate(
        deadlineNs: UInt64,
        evaluate: @escaping @Sendable () -> Bool
    ) async -> PredicateOutcome {
        let id: UInt64 = lock {
            _nextPendingExpectId &+= 1
            return _nextPendingExpectId
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<PredicateOutcome, Never>) in
                let immediate: PredicateOutcome? = lock {
                    if Task.isCancelled { return .cancelled }
                    // Initial eval inside the same lock that activity uses.
                    if evaluate() { return .passed }
                    let cancelDeadline = GlobalTickScheduler.shared.schedule(deadlineNs: deadlineNs) { [weak self] in
                        self?._takePendingExpect(id)?.resume(returning: .timeout)
                    }
                    _pendingExpects.append(PendingExpect(id: id, evaluate: evaluate, continuation: cont, cancelDeadline: cancelDeadline))
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
        } onCancel: {
            _takePendingExpect(id)?.resume(returning: .cancelled)
        }
    }

    /// Removes the pending wait `id`, and returns its continuation for the caller to resume
    /// outside the lock. Nil when the wait has already been resolved.
    private func _takePendingExpect(_ id: UInt64) -> CheckedContinuation<PredicateOutcome, Never>? {
        lock {
            guard let idx = _pendingExpects.firstIndex(where: { $0.id == id }) else { return nil }
            let pending = _pendingExpects.remove(at: idx)
            pending.cancelDeadline()
            return pending.continuation
        }
    }

    func fail(_ message: String, at fileAndLine: FileAndLine) {
        reportIssue(message, fileID: fileAndLine.fileID, filePath: fileAndLine.filePath, line: fileAndLine.line, column: fileAndLine.column)
    }

    func setExhaustionNote(_ note: String?) {
        lock { exhaustionNote = note }
    }

    /// Whether an exhaustion failure in `area` would be shown at all, as a failure or as a
    /// skipped assertion. Describing an unasserted write `customDump`s its values, so the
    /// exhaustion check skips that work for an area nobody will see.
    func _reportsExhaustion(of area: _ExhaustivityBits) -> Bool {
        lock {
            if let reset = settleDiscardReport { return reset.contains(area) }
            return exhaustivity.contains(area) || showSkippedAssertions
        }
    }

    /// Most unasserted writes an exhaustion failure lists one by one.
    static var _unassertedListLimit: Int { 50 }

    /// The "Modifications not asserted" list, capped at `_unassertedListLimit` entries. A
    /// model that wrote thousands of times between assertions (a loop) would otherwise
    /// `customDump` every write.
    func _unassertedList(_ updates: [ValueUpdate]) -> String {
        let limit = Self._unassertedListLimit
        var lines = updates.prefix(limit).map { $0.debugInfo().indent(by: 4) }
        if updates.count > limit {
            lines.append("… and \(updates.count - limit) more".indent(by: 4))
        }
        return lines.joined(separator: "\n\n")
    }

    func fail(_ message: String, for area: _ExhaustivityBits, at fileAndLine: FileAndLine) {
        // Every exhaustion failure routes through here, so this is the one place the
        // scope provenance needs to be attached.
        let annotated = lock { exhaustionNote }.map { "\(message)\n\n\($0)" } ?? message
        if let reset = lock({ settleDiscardReport }) {
            guard reset.contains(area) else { return }
            _reportDiagnostic("settle() discarded this; it did not fail the test (diagnostics: .settleDiscards):\n\n\(annotated)", at: fileAndLine)
        } else if lock({ exhaustivity.contains(area) }) {
            fail(annotated, at: fileAndLine)
        } else if lock({ showSkippedAssertions }) {
            _reportDiagnostic(annotated, at: fileAndLine)
        }
    }

    /// Records a soft (known-issue) failure: shown, not failing.
    /// Records a diagnostic's report: a warning under Swift Testing, which never fails the
    /// test but is shown on its own; elsewhere (XCTest) a known issue.
    func _reportDiagnostic(_ message: String, at fileAndLine: FileAndLine) {
        _KnownIssueObserver.current?(message)
        if _recordDiagnosticWarning(message, at: fileAndLine) { return }
        // The spelling follows the `IssueReporting` identity the manifest selects per
        // toolchain (see `Package.swift`): swift-issue-reporting 2.x (Swift 6.4+) deprecates
        // `withExpectedIssue` in favour of `_withKnownIssue` for exactly this use;
        // xctest-dynamic-overlay 1.x (< 6.4) has only `withExpectedIssue`.
        #if compiler(>=6.4)
        _withKnownIssue {
            fail(message, at: fileAndLine)
        }
        #else
        withExpectedIssue {
            fail(message, at: fileAndLine)
        }
        #endif
    }

    /// With `.settleDiscards` on, reports what resetting `bits` is about to discard, as known
    /// issues at the settle's call site. Call right before `_applyResetting`.
    func _reportSettleDiscards(_ bits: _ExhaustivityBits, at fileAndLine: FileAndLine) {
        guard lock({ diagnostics.contains(.settleDiscards) }) else { return }
        lock { settleDiscardReport = bits }
        defer { lock { settleDiscardReport = nil } }
        checkExhaustion(at: fileAndLine, includeUpdates: true, audits: false)
    }

    /// Resets exhaustivity categories within the lock. Called from settle(resetting:) settle paths in expect().
    func _applyResetting(_ bits: _ExhaustivityBits) {
        auditSettle(resetting: bits)
        lock {
            if bits.contains(.state) {
                expectedState = lastState
                valueUpdates.removeAll()
            }
            if bits.contains(.local) {
                dependencyMetadataUpdates.removeAll()
            }
            if bits.contains(.environment) || bits.contains(.preference) {
                dependencyPreferenceUpdates.removeAll()
            }
            if bits.contains(.events) {
                events.removeAll()
            }
            if bits.contains(.probes) {
                for probe in probes {
                    probe.resetValues()
                }
            }
        }
    }

    func checkExhaustion(at fileAndLine: FileAndLine, includeUpdates: Bool, checkTasks: Bool = false, capturedUpdates: [PartialKeyPath<Root>: [ValueUpdate]]? = nil, audits: Bool = true) {
        if checkTasks, _racyReadsEnabled { _racyCheckpoint(at: fileAndLine, quiet: true) }
        if audits { auditCheck(site: checkTasks ? .endOfTest : .afterExpect) }
        if checkTasks {
            for info in context.activeTasks + signalWork.activeTasks {
                let taskWord = info.tasks.count == 1 ? "task" : "tasks"
                fail("Models of type `\(info.modelName)` have \(info.tasks.count) active \(taskWord) still running", for: .tasks, at: fileAndLine)

                for (taskName, taskFileAndLine) in info.tasks {
                    fail("Active task '\(taskName)' of `\(info.modelName)` still running", for: .tasks, at: taskFileAndLine)
                }
            }
        }

        let events = lock { self.events }
        for event in events {
            fail("Event `\(String(customDumping: event.event))` sent from `\(event.context.typeDescription)` was not handled", for: .events, at: fileAndLine)
        }

        let probes = lock { self.probes }
        for probe in probes {
            let preTitle = "Expected probe not called" + (probe.name.map { " \"\($0)\":" } ?? ":")
            for value in probe.values {
                let message = value is NoArgs ? preTitle :
                    """
                    \(preTitle)
                        \(String(customDumping: value))
                    """
                fail(message, for: .probes, at: fileAndLine)
            }
        }

        // Read expectedState and lastState under a fresh lock so layers 1/2 detect any
        // concurrent writes to lastState that occurred after the clearing block. For layer 3
        // (valueUpdates), use the pre-captured snapshot when provided: it was captured inside
        // the same lock as the clearing block, eliminating the race window where a concurrent
        // activeAccessCallback could write a new entry between clearing and this read.
        //
        // The two state trees are DEEP-copied, not just read out. Copying the root alone
        // looks sufficient but is not: `didModify` updates `lastState` by mutating the
        // existing frozen tree IN PLACE (`_writeToFrozenState`, installing freshly-built
        // frozen child references), so a root copy still shares those mutable `Reference`
        // objects. The diff below must run OUTSIDE this lock — `diffMessage` walks model
        // state via `customMirror`, which re-enters the lock and would deadlock
        // cross-thread — so without the deep copy it walks a tree another thread is
        // concurrently editing, reading `Reference`s published after our lock acquire and
        // therefore with no happens-before edge to us. ThreadSanitizer reports that as
        // `Reference.context.getter` / `Reference.isSnapshot.getter` racing
        // `Reference.init` under `_ModelSourceBox.init(frozen:id:)`.
        //
        // `frozenCopy` rebuilds every node while preserving each `modelID`, so layer 2's
        // identity-only diff is unaffected. Cost is one deep copy per exhaustion check
        // (i.e. per `expect`), against `didModify`'s existing per-write copy of just the
        // changed value — the cheaper side of the trade, since writes outnumber expects.
        // The state, storage and preference checks below deep-copy the model tree and diff
        // it, and compare every written value. When none of those areas would be shown
        // (exhaustivity `.off` without `.skippedAssertions`) that is all wasted work, paid
        // on every passing `expect`, so go straight to the baseline reset.
        var reportedAreas: _ExhaustivityBits = []
        for area: _ExhaustivityBits in [.state, .local, .environment, .preference] where _reportsExhaustion(of: area) {
            reportedAreas.insert(area)
        }
        guard !reportedAreas.isEmpty else {
            _resetExhaustionBaseline()
            return
        }

        let snap = lock { (frozenCopy(expectedState), frozenCopy(lastState), valueUpdates) }
        let lastAsserted = snap.0
        let actual = snap.1
        let snapshotUpdates = capturedUpdates ?? snap.2

        let title = "State not exhausted"

        // Three layers of exhaustion checking.
        //
        // On the success path (includeUpdates = true), expectedState was just set to lastState
        // so layers 1 and 2 would always produce identical values — skip straight to layer 3.
        //
        // On the timeout/deinit path (includeUpdates = false), run the layers in order and
        // stop at the first one that produces output. This mirrors the original behavior
        // and avoids duplicate messages for the same change.
        //
        // Layer 1: structural diff without IDs (data fields only). Catches data changes cleanly
        // without ModelID noise.
        //
        // Layer 2: structural diff with IDs included. Only runs if layer 1 produced nothing —
        // meaning all data fields are identical. In that case the only possible difference is
        // the implicit ModelID, which indicates a child model was replaced with a new instance
        // that has the same field values.
        //
        // Layer 3: valueUpdates — per-property unasserted changes. Runs on the success path
        // always; on the timeout/deinit path only when layers 1 and 2 both produced nothing.
        // (On success path it catches writes that happened after the last asserted predicate;
        // on timeout path it catches changes invisible to the struct diff, e.g. multiple writes
        // that returned to the same value.)
        //
        // We use diffMessage() for layers 1 and 2. It uses Equatable.== as a pre-check before
        // running the structural diff, which filters out enum cases with function-typed associated
        // values (where == always returns false but customDump shows no difference).

        var reportedStateFailure = false

        // Layer 1: diff without IDs (data fields only).
        let layer1 = threadLocals.withValue(true, at: \.includeChildrenInMirror) {
            diffMessage(expected: lastAsserted, actual: actual, title: title)
        }
        // Suppress "Not equal but no difference detected" from layer-1 too.
        // Enum cases with function-typed associated values cause Equatable.== to return
        // false (functions can't be compared) but customDump shows no visible difference.
        if let message = layer1, !message.contains("Not equal but no difference detected") {
            fail(message, for: .state, at: fileAndLine)
            reportedStateFailure = true
        } else {
            // Layer 2: diff with IDs — only runs if layer 1 found nothing.
            // Catches identity-only changes: child model replaced with a new instance
            // that has the same field values, so only the implicit ModelID differs.
            let layer2 = threadLocals.withValue(true, at: \.includeImplicitIDInMirror) {
                diffMessage(expected: lastAsserted, actual: actual, title: title)
            }
            // Suppress "Not equal but no difference detected" results from layer-2.
            // This happens with enum cases that have function-typed associated values:
            // Equatable.== returns false (functions can't be compared) but customDump
            // shows no visible difference. These are false positives for the id-only diff.
            if let message = layer2, !message.contains("Not equal but no difference detected") {
                fail(message, for: .state, at: fileAndLine)
                reportedStateFailure = true
            }
        }

        // Layer 3: valueUpdates — only when layers 1/2 didn't fire.
        // On the success path, layers 1/2 produce no output because expectedState was
        // just set to lastState. Layer 3 catches any writes that fired after that reset.
        // On the timeout/deinit path, layer 3 catches changes invisible to the struct
        // diff (e.g. multiple writes to the same property that ended at the same value).
        //
        // With FIFO queues, each remaining entry in each queue is an unasserted transition.
        if !reportedStateFailure {
            // Flatten all queue entries into a single list for reporting.
            let allUpdates = _reportableUpdates(snapshotUpdates, in: reportedAreas)
            // Partition by area so state, local, environment, and preference storage are each reported
            // independently and respect their respective exhaustivity flags.
            for area: _ExhaustivityBits in [.state, .local, .environment, .preference] {
                let updates = allUpdates.filter { $0.area == area }
                if !updates.isEmpty, _reportsExhaustion(of: area) {
                    let areaTitle: String
                    switch area {
                    case .local: areaTitle = "Local not exhausted"
                    case .environment: areaTitle = "Environment not exhausted"
                    case .preference: areaTitle = "Preference not exhausted"
                    default: areaTitle = "State not exhausted"
                    }
                    fail("""
                        \(areaTitle): …

                        Modifications not asserted:

                        \(_unassertedList(updates))
                        """, for: area, at: fileAndLine)
                }
            }

            // Layer 3b: unasserted local/environment/preference storage on dependency models.
            // These are tracked separately because dependency models have no
            // root-relative WritableKeyPath and cannot be put in valueUpdates.
            let depMetaUpdates = lock { dependencyMetadataUpdates }
            if !depMetaUpdates.isEmpty {
                for area: _ExhaustivityBits in [.local, .environment] {
                    let updates = Array(depMetaUpdates.values.filter { $0.area == area })
                    if !updates.isEmpty, _reportsExhaustion(of: area) {
                        let areaTitle = area == .local ? "Local not exhausted" : "Environment not exhausted"
                        fail("""
                            \(areaTitle): …

                            Modifications not asserted:

                            \(_unassertedList(updates))
                            """, for: area, at: fileAndLine)
                    }
                }
            }

            let depPrefUpdates = lock { dependencyPreferenceUpdates }
            if !depPrefUpdates.isEmpty, _reportsExhaustion(of: .preference) {
                fail("""
                    Preference not exhausted: …

                    Modifications not asserted:

                    \(_unassertedList(Array(depPrefUpdates.values)))
                    """, for: .preference, at: fileAndLine)
            }
        }

        _resetExhaustionBaseline()
    }

    /// Resets the baseline so the next assert call starts from the current live state.
    private func _resetExhaustionBaseline() {
        lock {
            self.expectedState = self.lastState
            self.valueUpdates.removeAll()
            self.dependencyMetadataUpdates.removeAll()
            self.dependencyPreferenceUpdates.removeAll()
        }
    }

    /// Registers a `context.onModify` subscription for a read-only synthetic path
    /// (memoize keys) that fires `_noteActivity` when the path's value commits.
    /// One subscription per (context, path); the callback holds `self` weakly and
    /// the subscription dies with the context, so no cancellation handle is kept.
    private func registerReadOnlyPathWake<M: Model, Value>(context: Context<M>, path: KeyPath<M._ModelState, Value> & Sendable) {
        let key = DependencyMetadataKey(contextID: ObjectIdentifier(context), path: path)
        let isNew = lock {
            if readOnlyWakeKeys[key]?.context === context { return false }
            readOnlyWakeKeys[key] = WeakContext(context: context)
            return true
        }
        guard isNew else { return }
        // Registered outside the TestAccess lock — context.onModify takes the
        // context lock, and holding both here would invert the established
        // context → TestAccess lock order used by the didModify post-closures.
        _ = context.onModify(for: path) { [weak self] finished, _ in
            if finished { return nil }
            return { self?._noteActivity() }
        }
    }

    func install(_ probe: TestProbe) {
        // Set the activity notifier BEFORE adding the probe to the
        // tracking array. Order matters: a `probe.call()` racing with
        // install must either see `notifier == nil` (in which case the
        // probe isn't yet known to this TestAccess and the test isn't
        // yet waiting on it) or a fully-wired notifier. The reverse
        // order would let a probe call slip through with the probe
        // installed but no wake-up — exactly the race that lost activity
        // signals to parked `expect` calls.
        probe._setActivityNotifier { [weak self, weak probe] in
            if let probe { self?.auditShadow?.probeCalled(probe) }
            self?._noteActivity()
        }
        lock {
            if probes.contains(where: { $0 === probe }) { return }
            probes.append(probe)
        }
    }

    /// Returns `true` when `path` is declared `private`/`fileprivate` in model type `M`.
    ///
    /// Results are cached per model type: the first call for a given `M` traverses one
    /// model instance to discover its private key paths (visibility is type-level, so
    /// any instance gives the same result). Subsequent calls hit the cache directly.
    ///
    /// Must be called OUTSIDE `self.lock` because it acquires `self.lock` internally.
    func isPrivatePath<M: Model, Value>(_ path: WritableKeyPath<M, Value>, in model: M) -> Bool {
        classifyPaths(of: model).private.contains(path)
    }

    /// Why a write to the `@Model` property at `statePath` is kept out of exhaustivity, or `nil`
    /// when it is reportable. A test-side layer (innermost first) that names the property
    /// decides; otherwise `@ModelExcluded(.exhaustivity)` does.
    ///
    /// Must be called OUTSIDE `self.lock`: it takes it, and may read the live model once per
    /// model type to map a test-side key path to its backing path.
    func stateExclusionSource<M: Model, Value>(statePath: WritableKeyPath<M._ModelState, Value>, mStatePath: WritableKeyPath<M, Value>, context: Context<M>) -> ExhaustivityExclusionSource? {
        let layers = lock { exclusionLayers }
        for layer in layers.reversed() {
            if let verdict = layer.verdict(forStatePath: statePath, in: context) {
                return verdict ? .test : nil
            }
        }
        return classifyPaths(of: context._modelSeed).excluded.contains(mStatePath) ? .attribute : nil
    }

    /// Same as `stateExclusionSource`, for a context/preference storage key.
    func storageExclusionSource(_ storage: StorageExclusion?) -> ExhaustivityExclusionSource? {
        guard let storage else { return nil }
        let layers = lock { exclusionLayers }
        for layer in layers.reversed() {
            if let verdict = layer.verdict(forStorage: storage.key) {
                return verdict ? .test : nil
            }
        }
        return storage.excluded.contains(.exhaustivity) ? .storage : nil
    }

    private func classifyPaths<M: Model>(of model: M) -> (private: Set<AnyKeyPath>, excluded: Set<AnyKeyPath>) {
        let typeKey = ObjectIdentifier(M.self)
        return lock {
            if let cached = privatePathsByType[typeKey] {
                return (cached, excludedPathsByType[typeKey] ?? [])
            }
            // Build the set of private paths for M by traversing one instance.
            // `visit(with:includeSelf:false)` calls the macro-generated `visit(with:)`
            // body which emits `visitStatically(at: ..., visibility: .private)` for
            // each private property. Our collector intercepts those calls.
            var collector = LocalPrivatePathsCollector<M>()
            model.visit(with: &collector, includeSelf: false)
            privatePathsByType[typeKey] = collector.privatePaths
            excludedPathsByType[typeKey] = collector.excludedPaths
            return (collector.privatePaths, collector.excludedPaths)
        }
    }

    final class TesterAssertContext: TesterAssertContextBase, @unchecked Sendable {
        let events: () -> [Event]
        let fileAndLine: FileAndLine
        var predicate: AssertBuilder.Predicate?

        struct Access {
            var path: PartialKeyPath<Root>
            var modelName: String
            var propertyName: String?
            // Lazy: evaluated only when building error messages (outside the model lock).
            // Eagerly calling String(customDumping:) while holding NSRecursiveLock can hang
            // due to Swift runtime conformance-cache contention.
            var value: () -> String
            // The raw captured value from predicate evaluation time (type-erased).
            // Used by isEqualIncludingIds to compare against lastState without round-tripping
            // through `expected` (which may have stale/nil containers that crash on write).
            var capturedValue: () -> Any

            var apply: (inout Root) -> Void
            // Called during assertion clearing for accesses that need side-effect cleanup
            // beyond the standard valueUpdates path-based removal (e.g. dependency context storage).
            var additionalCleanup: (() -> Void)?
            // True for context/preference storage accesses: their values live in AnyContext.contextStorage,
            // not in the @Model struct fields. Writing them back to a frozen copy (which has no live context)
            // is a silent no-op, so they cannot participate in the isEqualIncludingIds round-trip check.
            // The predicate itself already verified the value is correct on the live model.
            var skipEqualityCheck: Bool
            // True when the Value type is itself a Model (e.g. TestHelper.summary: SummaryFeature).
            // Container-model accesses include a generation counter that increments on every child write,
            // so comparing the full struct value causes a false "not settled" result in isEqualIncludingIds
            // whenever a child property changes. Child-property accesses (e.g. SummaryFeature.destination)
            // are always recorded alongside the parent and check the actual leaf values with IDs — that is
            // sufficient to detect genuine in-flight backgroundCall batches.
            var isModelTypeValue: Bool
            // True when the Value type conforms to ModelContainer (Optional<M>, @ModelContainer enum cases).
            // These properties are accessed via ContainerCursor key paths — dynamic paths whose getter does
            // `get($0)!` (force-unwrap). ContainerCursor paths are only safe to read on the live model
            // hierarchy; reading them on a frozenCopy snapshot crashes because frozenCopy transforms
            // model identity and the cursor's identity key no longer matches.
            // Child-level accesses (e.g. SummaryFeature.destination.personalInfo leaf values) are always
            // recorded alongside and are sufficient to detect in-flight backgroundCall batches.
            var isContainerTypeValue: Bool

            init(path: PartialKeyPath<Root>, modelName: String, propertyName: String?, value: @escaping () -> String, capturedValue: @escaping () -> Any, apply: @escaping (inout Root) -> Void, additionalCleanup: (() -> Void)? = nil, skipEqualityCheck: Bool = false, isModelTypeValue: Bool = false, isContainerTypeValue: Bool = false) {
                self.path = path
                self.modelName = modelName
                self.propertyName = propertyName
                self.value = value
                self.capturedValue = capturedValue
                self.apply = apply
                self.additionalCleanup = additionalCleanup
                self.skipEqualityCheck = skipEqualityCheck
                self.isModelTypeValue = isModelTypeValue
                self.isContainerTypeValue = isContainerTypeValue
            }
        }

        var accesses: [Access] = []
        var eventsSent: IndexSet = []
        var eventsNotSent: [Event] = []
        var modelsNoLongerPartOfTester: [String] = []
        var probes: [(probe: TestProbe, value: Any)] = []

        init(events: @escaping () -> [Event], fileAndLine: FileAndLine) {
            self.events = events
            self.fileAndLine = fileAndLine
        }

        var predicateFileAndLine: FileAndLine { predicate?.fileAndLine ?? fileAndLine }

        struct Failure {
            var predicate: AssertBuilder.Predicate
            var accesses: [Access] = []
            var events: [Event] = []
            var modelsNoLongerPartOfTester: [String] = []
            var probes: [(TestProbe, Any)]
        }

        override func didSend<M: Model, E>(event: E, from context: Context<M>) -> Bool {
            let events = self.events()
            let index = events.indices.firstIndex { i in
                !eventsSent.contains(i) &&
                events[i].context === context &&
                (isEqual(events[i].event, event) ?? threadLocals.withValue(true, at: \.includeChildrenInMirror) { diff(events[i].event, event) == nil })
            }

            guard let index else {
                eventsNotSent.append(Event(event: event, context: context))
                return false
            }

            eventsSent.insert(index)
            return true
        }

        override func probe(_ probe: TestProbe, wasCalledWith value: Any) -> Void {
            probes.append((probe, value))
        }
    }

    var assertContext: TesterAssertContext? {
        TesterAssertContextBase.assertContext as? TesterAssertContext
    }
}

// MARK: - LocalPrivatePathsCollector

/// A `_ModelVisitor` that collects the LOCAL (non-root-relative) key paths of all
/// `private`/`fileprivate` properties declared on a single `@Model` type.
///
/// Plain-value private properties are recorded in `privatePaths`; model-typed and
/// container-typed properties are skipped (their child hierarchies are still tracked).
private struct LocalPrivatePathsCollector<State: Model>: _ModelVisitor {
    var privatePaths: Set<AnyKeyPath> = []
    var excludedPaths: Set<AnyKeyPath> = []

    mutating func visit<T>(path: WritableKeyPath<State, T>, visibility: PropertyVisibility) {
        if visibility.isPrivate {
            privatePaths.insert(path)
        } else if visibility.exclusions.contains(.exhaustivity) {
            excludedPaths.insert(path)
        }
    }

    // Model- and container-typed properties are traversed normally (not treated as private
    // even if the parent property itself is private). No-op to skip recursion here.
    mutating func visit<T: Model>(path: WritableKeyPath<State, T>) { }
    mutating func visit<T: ModelContainer>(path: WritableKeyPath<State, T>) { }
}

package struct UnwrapError: Error { package init() {} }

class TesterAssertContextBase: @unchecked Sendable {
    func didSend<M: Model, Event>(event: Event, from context: Context<M>) -> Bool { fatalError() }
    func probe(_ probe: TestProbe, wasCalledWith value: Any) -> Void { fatalError() }

    @TaskLocal static var assertContext: TesterAssertContextBase?
}

/// Lets the framework's own tests see the diagnostics a test records as known issues.
/// Swift Testing keeps known issues to itself, and replacing the issue reporters breaks the
/// pairing `withKnownIssue` relies on.
enum _KnownIssueObserver {
    @TaskLocal static var current: (@Sendable (String) -> Void)?
}
