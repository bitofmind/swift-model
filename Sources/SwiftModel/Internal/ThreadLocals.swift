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
    /// The ranked locks this thread holds. Only used while `LockOrder` is on.
    var heldLocks: [LockOrder.Held] = []
    @exclusivity(unchecked) var postTransactions: [(inout [() -> Void]) -> Void]? = nil
    /// Set while the end of a transaction collects its observers' updates (none runs until all
    /// are collected): the observers already collected, so each updates once per transaction.
    @exclusivity(unchecked) var observersCollectedAtTransactionEnd: Set<ObjectIdentifier>? = nil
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
    /// See `ModelAccess.active`. Set only by `usingActiveAccess`.
    @exclusivity(unchecked) var activeAccess: ModelAccess? = nil
    /// `true` while the closure of a `node.transaction` runs. See `ModelAccess.isInModelTaskContext`.
    var isInTransactionCallback = false
    /// `true` while the background-call queue starts its drain task. See `_GlobalJobRouting.bypass`.
    var bypassesJobRouting = false
    /// The scope of the innermost synchronous `ifAlive` running on this thread.
    var aliveScope: AliveScope? = nil
    /// Set by a write's check of the new value when it holds a model that can't be stored.
    var unstorableModel: UnstorableModel?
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
    /// The key of the frozen copy being built on this thread (`frozenCopy`, `mirrorCopy`),
    /// or 0. A frozen copy's references accept writes only while their own build runs (the
    /// build writes each frozen child into its frozen parent), and a test mirror's while
    /// `TestAccess` applies a write. See `Reference.acceptsSnapshotWrite`.
    var frozenBuildKey: UInt64 = 0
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
    /// Set while an observer's `performUpdate` re-evaluates its `access` closure
    /// (`ObservationTracking.update`). Lets memoize's access closure tell a re-tracking
    /// evaluation from its dirty-path synchronous read, so it always runs `produce()` and
    /// reads its dependencies again, even when a dirty read already stored a fresh value and
    /// cleared `isDirty`: the collector drops every subscription the evaluation doesn't read.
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
    /// directly (not through `update()`'s tracked evaluation). Read by
    /// `Context.trackedRead` and `Context.willAccessSyntheticPath` to skip
    /// BOTH the swift-model `ModelAccess.willAccess` dispatch and Apple's
    /// `registrar.access(...)` — so reads inside the synchronous dirty recompute
    /// don't leak to whatever outer observation is active (a SwiftUI body's
    /// `withObservationTracking`, a `ViewAccess` from `$model.debug`, a debug
    /// collector, etc.).
    ///
    /// Memoize's *own* dependency tracking is unaffected because the dirty-
    /// recompute branch doesn't need to re-track: the AccessCollector's
    /// onModify subscriptions stay live across recomputes, and the scheduled
    /// `performUpdate` re-tracks. The cache-miss / first-access path goes
    /// through `update()` and isn't flagged.
    @exclusivity(unchecked) var isInsideMemoizeProduce = false

    /// The memoize whose `produce()` is running on this thread, if any. A memoize read here
    /// registers it as a dependent, so a dependency change can mark it dirty synchronously.
    /// See `AnyContext.markMemoizeDirty(_:)`.
    @exclusivity(unchecked) var enclosingMemoize: AnyContext.MemoizeDependent?

    /// Set while an internal observer (`Observed`, `memoize`, `onChange`) evaluates its
    /// `access` closure (`ObservationTracking.update`). Model reads then skip Apple's
    /// `registrar.access(...)`: the observer's `AccessCollector` tracks them, and the
    /// registrar serves SwiftUI only.
    ///
    /// The first evaluation runs inline on the reading thread, so it can be nested in the
    /// reader's own `withObservationTracking` (a SwiftUI body reading a cold memoize).
    /// Observation merges nested accesses into the enclosing tracking, so without this every
    /// property the memoize reads would also become a dependency of the view, and a change
    /// that left the memoized value the same would still invalidate it.
    @exclusivity(unchecked) var skipsObservationRegistrar = false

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
