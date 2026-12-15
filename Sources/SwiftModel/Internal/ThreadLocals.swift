import Dependencies
import Foundation

/// Per-thread framework state (pthread-specific storage; see `threadLocals` below).
///
/// ## Exclusivity checking
/// The fields the model read and write paths consult on every access are
/// `@exclusivity(unchecked)`. A stored property on a class is otherwise guarded by Swift's
/// *dynamic* exclusivity enforcement: every read or write calls
/// `swift_beginAccess`/`swift_endAccess`, which look up the runtime's per-thread access set
/// and insert into it — ~25 ns each, paid several times per read (two flags in the
/// `_ModelSourceBox` subscript, three plus the shadow collector in `trackedRead`, the
/// override in `trackedRead`) and half a dozen times per observer-less write. That check can
/// only ever catch an overlapping access on the *same* thread (it is per-thread bookkeeping,
/// not a race detector). A `ThreadLocals` instance is confined to the thread that owns it,
/// and none of these fields is ever accessed that way: every scope helper (`withValue`,
/// `withForceDirectAccess`, `withUntrackedModelReads`) does a plain get, a plain set, runs
/// its body, then a plain set; nothing holds a `_modify`/`inout` access across a call, and
/// no accessor yields into user code. Dropping the check changes nothing observable.
/// Fields off both paths keep the default checking.
@usableFromInline
final class ThreadLocals: @unchecked Sendable {
    @exclusivity(unchecked) var postTransactions: [(inout [() -> Void]) -> Void]? = nil
    @exclusivity(unchecked) @usableFromInline var forceDirectAccess = false
    /// Set by the public `withUntrackedModelReads { }` scope. While `true`, the
    /// `_ModelSourceBox` read subscripts skip `trackedRead` entirely (no
    /// ObservationRegistrar access, no `ModelAccess.willAccess` dispatch, no child
    /// access stamping) and `willAccessSyntheticPath` / `_ModelContext.willAccess`
    /// return early — so reads register no observation dependencies anywhere.
    ///
    /// Unlike `forceDirectAccess`, reads still route through the context subscript
    /// and therefore still take the context lock — untracked reads stay memory-safe
    /// against concurrent writers; only the observation machinery is bypassed.
    ///
    /// Framework-driven dependency collection (`update()` in ObservationTracking,
    /// used by `node.memoize` and `Observed`) explicitly clears this flag around its
    /// `access()` evaluations so that a memoize/observer set up inside an untracked
    /// scope still registers its own dependencies.
    @exclusivity(unchecked) @usableFromInline var untrackedReads = false
    var didReplaceModelWithDestructedOrFrozenCopy = false
    var includeImplicitIDInMirror = false
    var includeChildrenInMirror = false
    /// When non-nil, `_ModelContext.mirror(of:children:)` operates in shallow snapshot mode.
    /// `0` means this is the root model — show its direct properties.
    /// Any positive value means this is a descendant model — return an empty mirror (type name only).
    /// Set via `threadLocals.withValue(0 as Int?, at: \.shallowMirrorDepth)` to scope to one snapshot.
    var shallowMirrorDepth: Int? = nil
    var isRestoringState = false
    /// Closures registered to run after the current postLockCallbacks pass completes.
    /// Non-nil only while postLockCallbacks are executing. Use this to schedule work
    /// that must run after ALL per-property onModify callbacks in a transaction batch.
    @exclusivity(unchecked) var postLockFlushes: [() -> Void]? = nil
    /// When non-nil, `TestAccess.didModify` and `willAccess` tag their `ValueUpdate`/`Access`
    /// entries with this area instead of the default `.state`. Set by `Context<M>` around
    /// the typed context storage path calls so context changes are reported under `.local`.
    var modificationArea: _ExhaustivityBits? = nil
    /// Guards against infinite recursion in `willAccessStorage`/`didModifyStorage`.
    /// Reading `readModel[keyPath: \M._ModelState[_metadata: storage.key]]` inside the TestAccess closure
    /// re-enters `willAccessStorage` through the context getter. This flag breaks that cycle.
    var isAccessingMetadataStorage = false
    /// Set while `TestAccess` is applying `Access.apply` closures to snapshot copies inside
    /// the `isEqualIncludingIds` lock. Writing through a `_preference` or `_metadata` keypath
    /// triggers `willAccessPreference`/`willAccessStorage`, which tries to create new keypaths
    /// via `_swift_getKeyPath` — a Swift-runtime operation that can deadlock when another
    /// runtime lock is already held. This flag causes those re-entrant `willAccess*` calls
    /// to return early, since snapshot comparison has no need for observation side effects.
    var isApplyingSnapshot = false
    /// The model whose `onCancel` closure is running (see `ModelAccess.isRemovedModelWork`).
    var cancellingOwner: TaskOwner? = nil
    /// Set while a SwiftUI binding from `@ObservedModel` writes back. SwiftUI can do that
    /// after the model was removed (a sheet resetting `isPresented` as it dismisses, a
    /// text field committing on focus loss); such writes are dropped without a report.
    var isBindingWrite = false
    /// When non-nil, the TestAccess `willAccess` closure for a preference keypath should use
    /// this pre-computed aggregated value instead of re-reading via `model.context![path]`.
    /// Set by `Context.willAccessPreferenceValue` before invoking the TestAccess closure,
    /// avoiding re-entry into `preferenceValue` (which would acquire child locks and deadlock).
    var precomputedPreferenceValue: Any? = nil
    /// When non-nil, the TestAccess `willAccess`/`didModify` closures for a context/preference
    /// storage path (_metadata / _preference stub subscripts) should use this pre-computed value
    /// instead of calling the `fatalError()` stub getter on `M._ModelState`.
    /// Set by `Context.willAccessStorage`/`didModifyStorage` before invoking the TestAccess closure.
    var precomputedStorageValue: Any? = nil
    /// The human-readable property name of the context or preference storage key currently
    /// being accessed/modified. Set by `Context<M>` around typed storage path calls so
    /// `TestAccess` can use it in `debugInfo` messages (e.g. `"context.isDarkMode"`)
    /// instead of falling back to `propertyName(from:path:)` which returns nil for synthetic paths.
    var storageName: String? = nil
    /// The identity and `excluded:` flags of the context/preference storage key being modified,
    /// set by `Context<M>` around the `TestAccess.didModify` call for a typed storage path so the
    /// test harness can honour `excluded: .exhaustivity` and test-side `excluding:`/`including:`
    /// key paths without reading the (stub) getter.
    var storageExclusion: StorageExclusion? = nil
    /// When `true`, the `update(with:index:)` function skips the `isSame` duplicate-suppression
    /// check and always fires `onUpdate`. Set by `Context.touch()` so that `Observed` callbacks
    /// re-emit the current value even when it hasn't changed.
    var forceObservation = false
    /// When non-nil, `invokeDidModify` defers `ObservationRegistrar` `willSet`/`didSet`
    /// notifications into this array instead of firing them inline. Drained at `withBatchedUpdates`
    /// scope exit. Non-nil only while a `withBatchedUpdates` scope is active on this thread.
    @exclusivity(unchecked) var pendingObservationNotifications: [() -> Void]? = nil
    /// Set to `true` immediately before `observe()` is called inside `performUpdate` for the
    /// `withObservationTracking` path. Allows memoize's inner access closure to detect that it
    /// is being called from an async `performUpdate` (rather than from `forceObserver` setup or
    /// the dirty-path synchronous read), so it can always call `produce()` and re-register
    /// `withObservationTracking` tracking — even when `isDirty=false` due to a concurrent
    /// `onUpdate` clearing it before this `performUpdate`'s `observe()` runs.
    @exclusivity(unchecked) var isInsideAsyncPerformUpdate = false
    /// When non-nil, `Context.trackedRead` / `Reference.readUntracked` return this value instead of the live
    /// model value. Set by `TestAccess.willAccess` in transitions mode so that predicate
    /// evaluation sees the front-of-queue historical value (or the expectedState baseline)
    /// rather than the current live state.
    /// Consumed by the `willAccess` returned closure, which `trackedRead` runs right after the projection.
    @exclusivity(unchecked) @usableFromInline var transitionOverrideValue: Any? = nil
    /// Monotonically incrementing counter set when an outer `node.transaction { }` begins.
    /// Each outer transaction gets a new unique ID; nested transactions see the outer ID.
    /// `TestAccess.didModify` captures this at write time so multiple writes to the same
    /// path within one transaction can be coalesced into a single `valueUpdates` entry.
    /// Zero means the write occurred outside any transaction.
    @exclusivity(unchecked) var currentTransactionID: UInt = 0
    /// `true` while a debug-side `customDump` is walking a model value (e.g. inside
    /// `emitDebugTrigger`'s `dumpForDebug`, or the initial-value capture in
    /// `ViewAccess.willAccess`). Read by `ViewAccess.willAccess` to skip BOTH
    /// dependency registration *and* `captureAccessStack` capture for property reads
    /// originating from the dump itself — otherwise every `.withValue` emit walks the
    /// model tree, registers each traversed property as a tracked dep, and pollutes
    /// the captured access-stack with the dump path (not user code). Scoped via
    /// `threadLocals.withValue(true, at: \.isInsideDebugDump) { … }` at every dump
    /// site that runs through stamped `ViewAccess`. Has no effect outside `#if DEBUG`.
    var isInsideDebugDump = false

    /// `true` while memoize's **dirty-recompute** path is calling `produce()`
    /// directly (not through `update()`'s `observe()` wrap). Read by
    /// `Context.trackedRead` and `Context.willAccessSyntheticPath` to skip
    /// BOTH the swift-model `ModelAccess.willAccess` dispatch and Apple's
    /// `registrar.access(...)` — so reads inside the synchronous dirty recompute
    /// don't leak to whatever outer observation is active (a SwiftUI body's
    /// `withObservationTracking`, a `ViewAccess` from `$model.debug`, a debug
    /// collector, etc.).
    ///
    /// Memoize's *own* dependency tracking is unaffected because the dirty-
    /// recompute branch doesn't need to re-track: the AccessCollector path's
    /// onModify subscriptions stay live across recomputes, and the
    /// `withObservationTracking` path re-tracks via the async `performUpdate`
    /// (which goes through `observe()`, not this flag). The cache-miss /
    /// first-access path also goes through `observe()` and isn't flagged.
    @exclusivity(unchecked) var isInsideMemoizeProduce = false

    /// The memoize whose `produce()` is running on this thread, if any. A memoize read here
    /// registers it as a dependent, so a dependency change can mark it dirty synchronously.
    /// See `AnyContext.markMemoizeDirty(_:)`.
    @exclusivity(unchecked) var enclosingMemoize: AnyContext.MemoizeDependent?

    /// Sibling of `isInsideMemoizeProduce`, set during the *async* memoize
    /// `observe()` path (registrar / `withObservationTracking` branch). Unlike
    /// `isInsideMemoizeProduce`, this flag only suppresses the SwiftModel-side
    /// `ViewAccess`/`TestAccess`/`DebugAccessCollector` dispatch — Apple's
    /// `registrar.access(...)` calls upstream still run so memoize's own
    /// `withObservationTracking` continues to capture the inner reads.
    ///
    /// Without this, every read inside the memoize body still fires through the
    /// model value's stamped access (the `accessBox._reference?.access` branch
    /// of `Context.trackedRead`, which `usingActiveAccess(nil)` does NOT
    /// clear). On a debug-tracked view the parent's `ViewAccess` then registers
    /// dependencies for whatever the memoize body touches and the trigger log
    /// attributes those reads to the parent — the very leakage the memoize
    /// is supposed to prevent.
    @exclusivity(unchecked) var isInsideMemoizeObserve = false

    /// Set while an observer's *first* `observe()` runs (`ObservationTracking.update`'s
    /// `withObservationTracking` branch). Model reads then skip Apple's `registrar.access(...)`
    /// and are tracked by the observer's gap shadow alone.
    ///
    /// The first `observe()` runs inline on the reading thread, so it can be nested in the
    /// reader's own `withObservationTracking` (a SwiftUI body, an outer `Observed` or memoize).
    /// Observation merges a nested tracking's accesses into the enclosing one, so every model
    /// property a memoize reads on its cold read would also become a dependency of the reader,
    /// once: the first change to any of them notified the reader even when the memoized value
    /// stayed the same. The shadow subscribes to the same reads synchronously, so the first
    /// change still schedules the re-evaluation, which runs on the background queue with no
    /// enclosing tracking and re-tracks through Apple as usual. Reads of plain `@Observable`
    /// objects are not model reads and still go through the inner `withObservationTracking`.
    @exclusivity(unchecked) var tracksModelReadsByShadowOnly = false

    /// While `isLockHeldBackgroundCallsScopeOpen` is set, `ObservationTracking.onObservedChange`
    /// defers its `backgroundCallQueue(performUpdate)` enqueue into this array
    /// (materialised on first use) instead of enqueuing inline. Used by all write paths (`Context.subscript._modify`,
    /// `Context.stateTransaction`, `Context.transaction(at:...)` and
    /// `Context.transaction(writeLockHolder:_:)`) to ensure that `performUpdate`
    /// does not start running on the cooperative pool until after the writer's
    /// lock-held + post-callback phases have completed.
    ///
    /// **The race this closes** — the `withObservationTracking` observation path
    /// has two listeners that both schedule `performUpdate` on the same writer:
    ///
    ///   1. Apple's `withObservationTracking.onChange` (one-shot) — fires
    ///      synchronously inside `Context.finishWrite` (registrar.willSet
    ///      callback dispatch) on the writer's thread, after the context lock is
    ///      released but while this scope is still open.
    ///   2. The shadow `AccessCollector` (gap-race detector, persistent
    ///      per-(context, path) subscription) — registered as a `context.onModify`
    ///      modifyCallback; fires as a *post-callback* via `runPostLockCallbacks`
    ///      *after* the writer releases the lock.
    ///
    /// Both call `onObservedChange`, which dedups via a shared `hasPendingUpdate`
    /// flag. If `performUpdate` starts running on the cooperative pool between
    /// Apple's onChange and the shadow's post-callback (a tight window that opens
    /// the moment Apple's onChange enqueues), it can clear `hasPendingUpdate=false`
    /// (it must clear BEFORE the next `observe()` re-registration to avoid losing
    /// the next write — see the comment in `performUpdate`). The shadow's
    /// post-callback then reads the just-cleared flag and schedules a duplicate
    /// `performUpdate` for the same write Apple already handled.
    ///
    /// Deferring the enqueue serialises both schedules against the writer's
    /// lock-held + post-callback window — by the time `performUpdate` can start,
    /// every `onObservedChange` for the current write has already made its dedup
    /// decision against the same `hasPendingUpdate` snapshot. This matches what
    /// the `AccessCollector` observation path already does naturally: its
    /// `onModify` returns the `backgroundCallQueue(performUpdate)` as a
    /// post-callback that `runPostLockCallbacks` invokes after lock release, so
    /// `performUpdate` never starts mid-write.
    ///
    /// Drained on the same thread, at the end of the outermost write, after the
    /// lock has been released and `runPostLockCallbacks` has finished. Nested
    /// writes share the outer scope's array — they append but don't drain. Items
    /// are invoked in registration order.
    @exclusivity(unchecked) var lockHeldBackgroundCalls: [() -> Void]? = nil

    /// `true` while a `lockHeldBackgroundCalls` scope is open on this thread (between
    /// `beginLockHeldBackgroundCallsScope` and the matching `end`). The scope used to be
    /// represented by `lockHeldBackgroundCalls != nil`, which meant every write stored an
    /// empty array into the thread-local and cleared it again — a retain/release pair on
    /// the process-wide empty-array singleton, i.e. one cache line every writing thread
    /// in the process contends on. The flag is a plain store; the array is materialised
    /// only when something is actually deferred (`ObservationTracking.onObservedChange`),
    /// which a write with no observers never does.
    @exclusivity(unchecked) var isLockHeldBackgroundCallsScopeOpen = false

    /// When non-nil, `Context.trackedRead` (real `_State` reads) and
    /// `Context.willAccessGapShadow` (synthetic-path reads: memoize sentinels,
    /// environment/local storage, preferences, the parents relationship) ALSO
    /// dispatch `willAccess` to this collector (in addition to the existing
    /// `activeAccess` / Apple registrar paths), giving observe()'s gap-race
    /// fix a way to register per-(context, path) `context.onModify`
    /// subscriptions synchronously with each read.
    ///
    /// Set by `ObservationTracking.observe()` for the `withObservationTracking`
    /// branch only. Outside that scope this is `nil` and incurs zero cost.
    /// Dispatched separately from `ModelAccess.active` because that task-local
    /// is intentionally kept `nil` inside observe() (see the comment block in
    /// `observe()` for why) — overriding it would inadvertently suppress
    /// Apple's `registrar.access(...)` via the
    /// `!(isInsideAsyncPerformUpdate && cachedActive != nil)` guard.
    @exclusivity(unchecked) var gapShadowCollector: ModelAccess? = nil

    /// `true` while `Cancellations.cancelAll()` / `cancelAll(for:)` is synchronously running
    /// its drained cancellables' `onCancel()` callbacks on this thread — i.e. while a model
    /// (or subtree) is being deactivated. Read by `Cancellations.register` to report work a
    /// user `onCancel` handler starts during teardown (it lands on a sealed store and never
    /// runs). Thread-local rather than a `@TaskLocal` so a `Task { }` spawned from such a
    /// handler does not inherit it: that task's later registrations race teardown from its own
    /// thread, the expected, silent case.
    var isDrainingCancellations = false

    var pendingStack = _PendingStackBox()

    fileprivate init() {}

    deinit {
        // Defensively clear the pending stack on thread exit. GCD threads can be
        // recycled many times across tests before the OS terminates them; clearing
        // here drains any incomplete model-init entries explicitly rather than as
        // part of the implicit _PendingStackBox field release.
        pendingStack.stack.removeAll()
    }

    /// `withValue(true, at: \.forceDirectAccess)` specialised to a direct field access.
    ///
    /// Every `ModelContainer` traversal wraps its per-element `.id` read in this scope
    /// (`MutableCollection.visit`, `AnchorVisitor.visitContainerCollection`,
    /// `updateContextForContainerCollection`, both `subscript(cursor:)` pairs), so it is
    /// paid O(N) times per reconciliation walk. The generic `withValue(_:at:)` helper
    /// applies a `ReferenceWritableKeyPath` three times per scope — one get and two sets,
    /// each a `swift_getAtKeyPath`/`swift_setAtKeyPath` runtime call — which measures
    /// ~270 ns per scope in Release, several times the cost of the read it wraps.
    /// Touching the stored property directly is ~2 ns.
    ///
    /// Same precedent (and same reasoning) as `withUntrackedModelReads`.
    @inline(__always)
    func withForceDirectAccess<T>(perform: () throws -> T) rethrows -> T {
        let previous = forceDirectAccess
        forceDirectAccess = true
        defer { forceDirectAccess = previous }
        return try perform()
    }

    func withValue<Value, T>(_ value: Value, at path: ReferenceWritableKeyPath<ThreadLocals, Value>, perform: () throws -> T) rethrows -> T {
        let prevValue = self[keyPath: path]
        defer {
            self[keyPath: path] = prevValue
        }
        self[keyPath: path] = value
        return try perform()
    }
}

#if os(WASI)
// WASI is single-threaded; a plain global suffices in place of pthread TLS.
private let _wasiThreadLocals = ThreadLocals()
@usableFromInline var threadLocals: ThreadLocals { _wasiThreadLocals }
#else
@usableFromInline var threadLocals: ThreadLocals {
    if let state = pthread_getspecific(threadLocalsKey) {
        return Unmanaged<ThreadLocals>.fromOpaque(state).takeUnretainedValue()
    }
    let state = ThreadLocals()
    pthread_setspecific(threadLocalsKey, Unmanaged.passRetained(state).toOpaque())
    return state
}

private let threadLocalsKey: pthread_key_t = {
    var key: pthread_key_t = 0
    // pthread_key_create's destructor parameter is annotated _Nonnull on Apple platforms
    // but remains nullable (void *) on Linux and Android, so the Swift signatures differ.
    #if os(Linux) || os(Android)
    let cleanup: @convention(c) (UnsafeMutableRawPointer?) -> Void = { state in
        guard let state else { return }
        Unmanaged<ThreadLocals>.fromOpaque(state).release()
    }
    #else
    let cleanup: @convention(c) (UnsafeMutableRawPointer) -> Void = { state in
        Unmanaged<ThreadLocals>.fromOpaque(state).release()
    }
    #endif
    pthread_key_create(&key, cleanup)
    return key
}()
#endif

/// Identity and exclusion flags of a storage key; see `ThreadLocals.storageExclusion`.
struct StorageExclusion {
    var key: AnyHashableSendable
    var excluded: ModelExclusion
}
