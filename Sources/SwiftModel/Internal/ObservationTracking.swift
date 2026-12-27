import Foundation
import CustomDump
import Dependencies
import Observation

/// Sentinel type used as the subscript index for the parents observation key path.
/// Using a dedicated type (rather than Void or Int) guarantees no collision with
/// user-defined subscripts on Model types.
struct _ParentsObservationKey: Hashable, Sendable {}

extension Model {
    // Synthetic key path used to make the `parents` relationship observable.
    // The obscure name and subscript form guarantee no collision with user-defined properties.
    // Never called directly — it exists solely so that `\M[_parentsObservationKey:]` is a valid
    // typed KeyPath<M, [ModelID]> that can be passed to willAccess / willSet / didSet.
    subscript(_parentsObservationKey _: _ParentsObservationKey) -> [ModelID] {
        context!.lock {
            (context!.parent?.anyModelID).map { [$0] } ?? []
        }
    }
}

extension Model {
    // Synthetic key path used to make environment values observable per-context.
    // The subscript uses `AnyHashableSendable` as both key and return type so the path is
    // always `KeyPath<M, AnyHashableSendable>` regardless of the stored value type.
    // Never called for its value — it exists solely so that `\M[environmentKey: key]` is a
    // valid typed KeyPath that can be passed to willAccess / willSet / didSet / modifyCallbacks.
    subscript(environmentKey key: AnyHashableSendable) -> AnyHashableSendable {
        key
    }
}

extension Model {
    // Synthetic key path used to make preference contributions observable per-context.
    // Analogous to `environmentKey` for context storage, but for bottom-up preferences.
    // Never called for its value — it exists solely so that `\M[preferenceKey: key]` is a
    // valid typed KeyPath that can be passed to willAccess / willSet / didSet / modifyCallbacks.
    subscript(preferenceKey key: AnyHashableSendable) -> AnyHashableSendable {
        key
    }
}

/// Internal update function for testing with explicit path control.
///
/// This function establishes observation tracking for a value accessed via the `access` closure
/// and calls `onUpdate` whenever the dependencies change. Dependencies are tracked by an
/// `AccessCollector`: one `context.onModify` subscription per property the `access` closure
/// reads, kept across re-evaluations. The closure's reads don't reach the observation
/// registrar, which serves SwiftUI only, so a reader's own `withObservationTracking` never
/// takes this observer's dependencies as its own.
///
/// ## Coalescing Behavior
///
/// When `useCoalescing` is enabled, multiple rapid dependency changes are batched into a single
/// update callback:
///
/// ```swift
/// // Without coalescing: 100 mutations → 100 onUpdate calls
/// for i in 1...100 { model.value = i }  // 100 updates fired
///
/// // With coalescing: 100 mutations → far fewer onUpdate calls
/// for i in 1...100 { model.value = i }  // one per drain cycle the loop spans
/// ```
///
/// ### Transaction Handling
///
/// Coalescing behavior changes based on whether mutations occur inside or outside a transaction:
///
/// **Inside Transaction** (`node.transaction { }`):
/// - Updates are **deferred until transaction completes** (queued in `threadLocals.postTransactions`)
/// - Coalescing still applies: `hasPendingUpdate` flag prevents duplicate scheduling
/// - All mutations complete, then single coalesced update fires
/// - Result: 10 mutations → 0 updates during transaction → 1 update after
///
/// **Outside Transaction**:
/// - Updates are **deferred to background** using `backgroundCall`
/// - Uses `Task.detached` with cooperative yielding for responsiveness
/// - First mutation sets `hasPendingUpdate = true`, schedules coalesced update
/// - Subsequent mutations skip scheduling (update already pending)
/// - Coalesced update clears `hasPendingUpdate` flag when complete
/// - Result: mutations that land while an update is pending share it. The drain runs in
///   parallel with the writer, so a long burst gets one update per drain cycle it spans
///   (100 back-to-back writes → roughly 10-50 on an M-series Mac), not a single update.
///
/// This ensures:
/// - Transactions are atomic: no partial state visible to observers during transaction
/// - Background updates don't block the calling thread
/// - Coalescing benefits (100x fewer updates) apply in both scenarios
///
/// ## Coalescing
///
/// When `useCoalescing` is enabled, the `update` mechanism uses two techniques to reduce redundant recomputations:
///
/// ### 1. hasPendingUpdate Flag (Both paths)
/// - Tracks whether an update is already scheduled for this observer
/// - When a dependency changes while an update is pending, skip scheduling another update
/// - Result: Multiple rapid mutations are coalesced into a single recomputation
///
/// ### 2. BackgroundCalls Batching
/// - Updates go through `backgroundCall()` which batches callbacks using `Task.yield()`
/// - Works both inside and outside transactions
/// - When used with `didModify` callback and dirty tracking:
///   - `didModify` marks cache dirty immediately (synchronous)
///   - Cache access checks dirty flag and recomputes on-demand if needed
///   - `backgroundCall` batches the `onUpdate` notifications
///   - This ensures fresh values are always available while reducing redundant recomputations
///
/// ### Performance Impact
/// - With coalescing + dirty tracking: 100 mutations in a transaction → 1-2 recomputes; outside a
///   transaction, one per background drain cycle the burst spans (see above)
/// - Without coalescing: 100 mutations → 100 recomputes
/// - The `didModify` callback enables coalescing to work safely inside transactions by providing
///   immediate dirty flag updates, while `backgroundCall` batches the observation notifications
///
/// ## Parameters
///
/// - Parameters:
///   - initial: Whether to call `onUpdate` with the initial value immediately
///   - isSame: Optional equality check to skip duplicate updates (nil = always update)
///   - useCoalescing: Enable update coalescing (default: false for backward compatibility)
///   - needsEveryChange: With coalescing, asked at each change whether to update at once instead.
///     A memoize does while an observer that doesn't merge changes reads it.
///   - didModify: Optional callback fired immediately when ANY dependency changes (before coalescing). Receives `true` when the change was forced (e.g. via `node.touch()`). Used by memoize for dirty tracking.
///   - access: Closure that accesses the value and establishes dependencies
///   - onUpdate: Callback fired when dependencies change (or immediately if `initial` is true)
///
/// - Returns: Cancellation function that tears down observation tracking
///
/// ## Thread Safety
///
/// This function is thread-safe and can be called from any thread. The observation tracking
/// and coalescing mechanisms are protected by appropriate synchronization primitives.
///
/// ## Example
///
/// ```swift
/// let model = MyModel().withAnchor()
/// 
/// let cancel = update(
///     initial: true,
///     isSame: { $0 == $1 },
///     useCoalescing: true,
///     access: { model.computedValue },
///     onUpdate: { value in
///         print("Value changed to: \(value)")
///     }
/// )
///
/// // Later: cancel observation
/// cancel()
/// ```
/// Returns a `(cancel, forceNextUpdate)` pair.
/// - `cancel`: Call to unsubscribe from observations.
/// - `forceNextUpdate`: Call to set the `forceNext` flag so the next `update(with:)` call
///   bypasses `isSame`, even when the value hasn't changed. Used by `node.touch()`.
internal func update<T: Sendable>(
    initial: Bool,
    isSame: (@Sendable (T, T) -> Bool)?,
    useCoalescing: Bool = false,
    needsEveryChange: AnyContext.NeedsEveryChange? = nil,
    didModify: (@Sendable (Bool) -> Void)? = nil,
    backgroundCallQueue: BackgroundCallQueue = backgroundCall,
    access rawAccess: @Sendable @escaping () -> T,
    onUpdate: @Sendable @escaping (T) -> Void
) -> (cancel: @Sendable () -> Void, forceNextUpdate: @Sendable () -> Void) {
    // Dependency-collection evaluations must never inherit a caller's
    // `withUntrackedModelReads` scope: a memoize or `Observed` whose first access
    // happens inside such a scope would otherwise register no dependencies and go
    // permanently stale. Clearing applies only to the inherited scope — an explicit
    // `withUntrackedModelReads` *inside* the access body still works.
    let access: @Sendable () -> T = {
        let tl = threadLocals
        return tl.untrackedReads ? tl.withValue(false, at: \.untrackedReads, perform: rawAccess) : rawAccess()
    }
    // Versioning for stale update detection
    // `index` is incremented before each recomputation to invalidate in-flight updates
    let last = LockedValue((value: T?.none, index: 0))
    
    // updateLock ensures only one update processes at a time, preventing race conditions
    // when multiple threads trigger updates simultaneously
    let updateLock = NSRecursiveLock()

    // Shared force flag for this observer. Set when node.touch() fires one of its
    // subscriptions; a synchronous (uncoalesced) update also sees the
    // threadLocals.forceObservation thread-local, a coalesced one only this flag.
    let forceNext = LockedValue(false)
    
    /// Core update logic that:
    /// 1. Checks if this update is stale (index mismatch) - prevents out-of-order updates
    /// 2. Applies isSame check to skip duplicate values
    /// 3. Calls onUpdate if the value actually changed
    ///
    /// This function is called AFTER recomputation, either:
    /// - Immediately (when coalescing disabled)
    /// - Asynchronously via backgroundCall (when coalescing enabled)
    @Sendable func update(with value: T, index: Int) {
        updateLock.withLock {
            let (shouldUpdate, wasForced): (Bool, Bool) = last.withValue { last in
                // Stale update check: if index doesn't match, this update is outdated
                // A newer recomputation has started, so skip this one
                guard index == last.index else {
                    return (false, false)
                }

                // isSame check: skip if value hasn't actually changed.
                // Bypass when:
                // - threadLocals.forceObservation is set (synchronous AccessCollector path)
                // - forceNext is set (by touch, read by a coalesced update)
                let forced = threadLocals.forceObservation || forceNext.withValue { force in
                    defer { force = false }
                    return force
                }
                if let isSame, !forced {
                    if let last = last.value, isSame(last, value) {
                        return (false, false)  // Value unchanged, skip onUpdate
                    } else {
                        last.value = value  // Value changed, update cache
                    }
                }

                return (true, forced)
            }

            if shouldUpdate {
                if wasForced && !threadLocals.forceObservation {
                    // Propagate the force flag into the onUpdate call so that any nested
                    // observers (e.g. Observed { c } watching a memoized property) also
                    // bypass their own isSame checks and re-emit the current value.
                    threadLocals.withValue(true, at: \.forceObservation) {
                        onUpdate(value)
                    }
                } else {
                    onUpdate(value)
                }
            }
        }
    }

    @Sendable func updateInitial(with value: T) {
        // The initial emission must participate in the same ordering discipline as
        // update(with:index:). Dependencies are registered synchronously (inside
        // observe()/reset) before this runs, so a concurrent write can already have
        // recomputed and emitted a newer value (index > 0) by the time the initial
        // value is delivered. Emitting the stale initial value after it would hand
        // the consumer out-of-order values and — with isSame — cache a value that
        // suppresses the eventual re-emission when state returns to the newer one.
        // The first performUpdate always emits (the cache is still empty when it
        // wins the race), so dropping the stale initial value here preserves the
        // `initial: true` guarantee: the consumer's first emission is simply the
        // fresher value.
        updateLock.withLock {
            let isFirst = last.withValue { last in
                guard last.index == 0 else { return false }
                if last.value == nil {
                    last.value = value
                }
                return true
            }

            if isFirst, initial {
                onUpdate(value)
            }
        }
    }

    let hasPendingUpdate = LockedValue(false)
    
    // What this observer tells the memoizes it reads: always when it doesn't merge changes.
    let readerNeedsEveryChange: AnyContext.NeedsEveryChange? = useCoalescing ? needsEveryChange : { @Sendable _ in true }

    let collector = AccessCollector(needsEveryChange: readerNeedsEveryChange) { collector, force in
        // A subscription firing while cancellation is racing must not schedule
        // further work into a finished consumer.
        if collector.isCancelled { return nil }

        // Call didModify immediately when dependency changes (for dirty tracking).
        // `force` is true when the change was triggered by node.touch().
        didModify?(force)
        if force {
            forceNext.setValue(true)
        }

        // Asked per change, since readers come and go. An update that is already queued still
        // runs; it finds nothing new to report.
        var visited: Set<AnyContext.MemoizeDependent.ID> = []
        let isMerging = useCoalescing && !(needsEveryChange?(&visited) ?? false)

        // Coalescing: skip if update already pending
        if isMerging {
            let shouldSchedule = hasPendingUpdate.withValue { pending in
                if pending {
                    return false  // Already have pending update
                } else {
                    pending = true
                    return true
                }
            }

            guard shouldSchedule else { return nil }
        } else if threadLocals.observersCollectedAtTransactionEnd?.insert(ObjectIdentifier(collector)).inserted == false {
            // A transaction is one change, however many writes it made.
            return nil
        }

        let performUpdate: @Sendable () -> Void = {
            // A performUpdate already queued on the background call queue (or as
            // a writer's post-lock callback) when cancel lands must not call
            // access() on a possibly deactivated model, and must not recompute
            // into a finished consumer. Re-registration after cancel is blocked
            // independently — willAccess drops registrations once cancelled.
            if collector.isCancelled { return }

            let (value, index) = last.withValue { last in
                last.index = last.index &+ 1

                // Clear hasPendingUpdate BEFORE collector.reset() re-registers callbacks.
                // Holding last's lock ensures only one performUpdate runs at a time.
                // Any mutation firing onModify during re-registration sees hasPendingUpdate=false
                // and schedules a new performUpdate, which blocks on last's lock until we finish.
                // Clearing it afterwards would lose that mutation: its callback would see the
                // stale `true` and skip scheduling, and nothing would run again.
                if useCoalescing {
                    hasPendingUpdate.setValue(false)
                }

                // Tell memoize's access closure that this evaluation re-tracks, so it always
                // runs produce() rather than returning its cached value. A dirty read can have
                // stored a fresh value (clearing isDirty) before this runs; returning that
                // value without reading anything would make reset() cancel every subscription.
                let value = collector.reset {
                    usingActiveAccess(collector) {
                        threadLocals.withValue(true, at: \.isInsideAsyncPerformUpdate) {
                            threadLocals.withValue(true, at: \.skipsObservationRegistrar) {
                                access()
                            }
                        }
                    }
                }

                return (value, last.index)
            }

#if DEBUG
            _updateWillDeliver.value?()
#endif
            update(with: value, index: index)
        }

        if isMerging {
            // backgroundCallQueue schedules on next runloop iteration, allowing multiple
            // mutations to coalesce into a single update callback.
            return {
                backgroundCallQueue(performUpdate)
            }
        } else {
            // Coalescing disabled: return callback to execute via context
            // The callback will be deferred if inside a transaction, or executed
            // immediately otherwise, based on context.onModify behavior
            return performUpdate
        }
    }

    // The collector tracks the reads; they must not also reach the registrar, or a
    // reader's own `withObservationTracking` (a SwiftUI body that reads a cold memoize)
    // would take this observer's dependencies as its own.
    let value = collector.reset {
        usingActiveAccess(collector) {
            threadLocals.withValue(true, at: \.skipsObservationRegistrar) {
                access()
            }
        }
    }

    updateInitial(with: value)

    return (
        cancel: {
            collector.cancel()
        },
        forceNextUpdate: {
            forceNext.setValue(true)
        }
    )
}

#if DEBUG
/// Test-only: called when a re-evaluation has its value and is about to deliver it, on the
/// thread that evaluated it. A test holds it here (`MemoizeHazardTests`, hazard 31 in
/// `Docs/Contributing/Memoize.md`).
let _updateWillDeliver = LockedValue<(@Sendable () -> Void)?>(nil)
#endif

private final class AccessCollector: ModelAccess, @unchecked Sendable {
    let onModify: @Sendable (AccessCollector, Bool) -> (@Sendable () -> Void)?
    let needsEveryChange: AnyContext.NeedsEveryChange?
    let active = LockedValue<(active: [Key: @Sendable () -> Void], added: Set<Key>, cancelled: Bool)>(([:], [], false))

    struct Key: Hashable, @unchecked Sendable {
        var id: ModelID
        var path: AnyKeyPath
    }

    init(needsEveryChange: AnyContext.NeedsEveryChange?, onModify: @Sendable @escaping (AccessCollector, Bool) -> (@Sendable () -> Void)?) {
        self.needsEveryChange = needsEveryChange
        self.onModify = onModify
        super.init(useWeakReference: false)
    }

    deinit {
        for cancel in active.value.active.values {
            cancel()
        }
    }

    var isCancelled: Bool {
        active.value.cancelled
    }

    /// Sticky cancellation: once set, no subscription survives and none can be
    /// (re-)registered. The registered onModify closures strongly capture the
    /// collector, so any subscription that outlives cancellation keeps the whole
    /// observer recomputing for the life of the context. Cancel must therefore win
    /// even against an in-flight `reset` (e.g. a performUpdate already queued on the
    /// background call queue): `willAccess` checks the flag — under the same lock —
    /// both before registering and when storing a registration that raced with
    /// cancel, and `reset`'s final diff drains everything once the flag is set.
    func cancel() {
        let cancels = active.withValueInPlace { state in
            state.cancelled = true
            defer { state.active.removeAll() }
            return Array(state.active.values)
        }

        for cancel in cancels {
            cancel()
        }
    }

    func reset<Value>(_ access: () -> Value) -> Value {
        let keys = active.withValueInPlace {
            $0.added.removeAll(keepingCapacity: true)
            return Set($0.active.keys)
        }

        let value = access()

        // Single critical section for the read-compute-swap of the active set: a
        // concurrent cancel() can land anywhere around access(), so the diff must be
        // computed against — and applied to — one consistent snapshot, with the
        // cancelled check part of the same section. (The registrations themselves
        // happen in willAccess and stay outside this lock.)
        let cancels = active.withValueInPlace { state -> [@Sendable () -> Void] in
            if state.cancelled {
                defer { state.active.removeAll() }
                return Array(state.active.values)
            }

            let noLongerActive = keys.subtracting(state.added)
            return noLongerActive.compactMap { state.active.removeValue(forKey: $0) }
        }

        for cancel in cancels {
            cancel()
        }

        return value
    }

    override var shouldPropagateToChildren: Bool { false }

    override func willAccess<M: Model, T>(from context: Context<M>, at path: @autoclosure () -> (KeyPath<M._ModelState, T> & Sendable)) -> (() -> Void)? {
        let path = path()
        let key = Key(id: context.anyModelID, path: path)

        let needsRegistration = active.withValueInPlace { state in
            guard !state.cancelled else { return false }
            state.added.insert(key)
            return state.active[key] == nil
        }

        guard needsRegistration else { return nil }

        // Make sure to call this outside active lock to avoid dead-locks with context lock.
        let cancellation = context.onModify(for: path, needsEveryChange: needsEveryChange) { finished, force in
            if finished { return {} }
            return self.onModify(self, force)
        }

        // A cancel() — or a concurrent reset registering the same key — may have won
        // the race while the subscription was registered outside the lock. In either
        // case this subscription must not be kept: cancel it instead of storing (or
        // overwriting, which would leak the earlier registration as a zombie).
        let stale = active.withValueInPlace { state -> (@Sendable () -> Void)? in
            if state.cancelled || state.active[key] != nil {
                return cancellation
            }
            state.active[key] = cancellation
            return nil
        }
        stale?()

        return nil
    }
}

/// Returns true if `lhs` and `rhs` represent the same value based on identity semantics:
/// - Model with Equatable: compared by == (respects user-defined equality)
/// - Model without Equatable: compared by ModelID (identity)
/// - ModelContainer (Array, Optional, …): compared by element ModelIDs (containerIsSame)
/// - Equatable (non-model types): compared by ==
/// - Otherwise: always returns false (always trigger)
///
/// Ordering matters for two reasons:
/// 1. `Model` before `ModelContainer` — `Model: ModelContainer`, so a plain model would be
///    caught by the ModelContainer branch, where `containerIsSame` falls through to `false`
///    (always-trigger) instead of comparing by identity.
/// 2. `ModelContainer` before `Equatable` — `Array<M>: Equatable when M: Equatable`, so an
///    array of equatable models would use `Array.==` (value comparison) instead of element identity.
func dynamicEqual<T>(_ lhs: T, _ rhs: T) -> Bool {
    if let l = lhs as? any Model {
        if let le = l as? any Equatable {
            return _dynamicEquatableEqual(le, rhs)
        }
        return l.modelID == (rhs as! any Model).modelID
    }
    if let l = lhs as? any ModelContainer {
        return _dynamicContainerEqual(l, rhs)
    }
    if let l = lhs as? any Equatable {
        return _dynamicEquatableEqual(l, rhs)
    }
    return false
}

private func _dynamicContainerEqual<T: ModelContainer>(_ lhs: T, _ rhs: Any) -> Bool {
    guard let r = rhs as? T else { return false }
    return containerIsSame(lhs, r)
}

func _dynamicEquatableEqual<T: Equatable>(_ lhs: T, _ rhs: Any) -> Bool {
    guard let r = rhs as? T else { return false }
    return lhs == r
}

/// Builds a typed isSame closure once (for memoize first-access setup) based on the type's identity semantics.
/// Uses the same ordering as `dynamicEqual` — see that function's doc comment for the rationale.
/// Uses existential casting inside closures because Swift cannot infer static conformance from a runtime `is` check.
func buildObservationIsSame<T>(_ type: T.Type) -> (@Sendable (T, T) -> Bool)? {
    if T.self is any Model.Type {
        if T.self is any Equatable.Type {
            return { l, r in
                guard let le = l as? any Equatable else { return false }
                return _dynamicEquatableEqual(le, r as Any)
            }
        }
        return { l, r in (l as! any Model).modelID == (r as! any Model).modelID }
    }
    if T.self is any ModelContainer.Type {
        return { l, r in
            guard let lc = l as? any ModelContainer else { return false }
            return _dynamicContainerEqual(lc, r as Any)
        }
    }
    if T.self is any Equatable.Type {
        return { l, r in
            guard let le = l as? any Equatable else { return false }
            return _dynamicEquatableEqual(le, r as Any)
        }
    }
    return nil
}

/// Implemented by `Optional` alone, so generic code can look inside an optional value: the
/// framework's equality checks, and ``ModelRef``'s `alive` / `ifAlive`, which unwrap an optional
/// reference. Public only because `ModelRef`'s constrained extensions name it; not API.
public protocol _Optional {
    associatedtype Wrapped
    var _wrapped: Wrapped? { get }
}

extension Optional: _Optional {
    public var _wrapped: Wrapped? { self }
}

extension _Optional {
    var isNil: Bool { _wrapped == nil }
}

private func isNil<T>(_ value: T) -> Bool {
    (value as? any _Optional)?.isNil ?? false
}

