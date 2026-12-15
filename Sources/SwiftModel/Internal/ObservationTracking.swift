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
            context!.parents.map { $0.anyModelID }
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
/// and calls `onUpdate` whenever the dependencies change. It supports both AccessCollector
/// (default, works on all OS versions) and withObservationTracking (macOS 14+, opt-in) observation paths.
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
/// ## Observation Paths
///
/// ### withObservationTracking (default on supported platforms)
/// - Requires macOS 14.0+, iOS 17.0+, watchOS 10.0+, tvOS 17.0+
/// - Uses Swift's native `@Observable` and `withObservationTracking`
/// - Better integration with SwiftUI's observation system
/// - Completely rebuilds tracking on each update (by design of Swift's API)
///
/// ### AccessCollector (fallback and opt-in via `.disableObservationRegistrar`)
/// - Works on all OS versions (no macOS 14+ requirement)
/// - Uses custom dependency tracking with incremental updates
/// - **Optimization**: Reuses subscriptions when dependencies remain stable
/// - More efficient for high-frequency updates with stable observation patterns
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
///   - useWithObservationTracking: Which observation path to use (true = withObservationTracking [default], false = AccessCollector)
///   - useCoalescing: Enable update coalescing (default: false for backward compatibility)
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
///     useWithObservationTracking: false,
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
    useWithObservationTracking: Bool,
    useCoalescing: Bool = false,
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

    // Shared force flag for this observer. Set to true by node.touch() (via either the
    // threadLocals.forceObservation thread-local for the synchronous AccessCollector path,
    // or the forceNext flag for the asynchronous withObservationTracking path).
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
                // - forceNext is set (asynchronous withObservationTracking path, set by touch)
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

    if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *), useWithObservationTracking {
        // withObservationTracking path (opt-in)
        // Uses Swift's native Observable tracking with main thread bridging for SwiftUI compatibility
        let hasBeenCancelled = LockedValue(false)
        let hasPendingUpdate = LockedValue(false)

        // Box for performUpdate so observe()'s onChange closure can reference it
        let performUpdateBox = LockedValue<(@Sendable () -> Void)?>(nil)

        // ── Registration-gap race fix ──────────────────────────────────────────
        // PERSISTENT shadow `AccessCollector` that lives for the observer's full
        // lifetime, dispatched via `threadLocals.gapShadowCollector` inside the
        // observe()-time WOT closure. Closes two complementary gap-races on the
        // `withObservationTracking` path:
        //
        //   Gap A — *intra-observe()*: between the WOT closure returning and
        //   `onChange` installation. A write that lands here finds no Apple
        //   listener; the shadow's per-(context, path) `context.onModify`
        //   subscription, registered synchronously inside `willAccess`, catches
        //   it.
        //
        //   Gap B — *inter-observe()*: between performUpdate clearing
        //   `hasPendingUpdate` (the previous onChange has already fired and
        //   consumed itself; it's a one-shot) and the next observe()'s WOT
        //   installing a fresh onChange. The shadow's subscriptions PERSIST
        //   across observe() calls, so any write in this window still fires
        //   them. Without persistence, this window leaks the same way Apple's
        //   one-shot does.
        //
        // The shadow's `onModify` closure feeds `onObservedChange()` directly —
        // same coalescing dedup (`hasPendingUpdate`) as Apple's `onChange`, so
        // a write that fires both listeners only triggers one performUpdate.
        //
        // Per-(context, path) precision matters: a global counter approach
        // falsely fires for writes to unrelated properties anywhere in the
        // process. The shadow only subscribes to properties the user's
        // `access` closure *actually reads*, so unrelated writes (and writes
        // to the same context's untracked properties) are correctly ignored.
        //
        // Coverage spans BOTH read families: real `_State` reads dispatch the
        // shadow in `Context.trackedRead`, and synthetic-path reads
        // (memoize sentinels, environment/local storage, preferences, the
        // parents relationship) dispatch it via `Context.willAccessGapShadow`
        // — those would otherwise register only in Apple's one-shot tracking
        // (`willAccessSyntheticPath`; `_ModelContext.willAccess` short-circuits
        // on `isInsideMemoizeObserve` for the whole observe() body), leaving
        // Gaps A/B open for synthetic dependencies.
        //
        // The shadow is dispatched via `threadLocals.gapShadowCollector` (not
        // via `usingActiveAccess`) because the existing `usingActiveAccess(nil)`
        // + `isInsideMemoizeObserve` machinery must be preserved inside
        // observe(): setting shadow as the active access would inadvertently
        // suppress Apple's `registrar.access(...)` via the
        // `!(isInsideAsyncPerformUpdate && cachedActive != nil)` guard in
        // `Context.trackedRead`, breaking ALL observation.
        //
        // Each `observe()` call wraps its WOT in `shadow.reset { ... }` so the
        // collector diffs the newly-accessed (context, path) set against the
        // previous one: re-accessed properties keep their existing subscription
        // (no churn), newly-accessed properties get fresh subscriptions, and
        // properties no longer accessed have their subscriptions cancelled.
        // This matches the AccessCollector path's own steady-state behaviour.
        //
        // Idea adapted from Apple's `Observation.Observations` AsyncSequence
        // (SE-0475), which closes the same gap with a `dirty` tombstone bit
        // checked atomically with iterator-continuation parking. We use a
        // per-property AccessCollector because our pipeline schedules a
        // re-run rather than resuming an iterator, and we need per-(context,
        // path) precision to avoid false positives in observers that read a
        // subset of a context's properties.
        //
        // See `TaskIdSerializationTests.taskIdBodiesNeverRunConcurrently` for
        // the regression test, and the `_accessCollector` variant for the
        // diagnostic baseline that demonstrates AccessCollector is naturally
        // race-free.
        let shadow = AccessCollector { _, _ in
            return { onObservedChange() }
        }

        // Shared change handler used by withObservationTracking.onChange AND by the
        // shadow's `onModify` post-callback. Three deferral tiers determine when
        // `performUpdate` is enqueued onto the background drain queue:
        //
        // 1. Inside a `node.transaction { … }`: append to `threadLocals.postTransactions`.
        //    Drained when the transaction defer runs (still under the context lock,
        //    before `lock.unlock()`).
        //
        // 2. Inside a single-write lock-held window (`threadLocals.isLockHeldBackgroundCallsScopeOpen`):
        //    append to `threadLocals.lockHeldBackgroundCalls`. Drained on the SAME thread after the
        //    writer's `lock.unlock()` and `runPostLockCallbacks` finish. This matches
        //    what `AccessCollector` already does naturally — it returns the
        //    `backgroundCallQueue(performUpdate)` as a post-callback rather than
        //    enqueuing it inline.
        //
        // 3. Outside both (e.g. a touch-driven force fire, a memoize initial
        //    activation): enqueue inline.
        //
        // Why tier 2 matters: `performUpdate`'s `last.withValue` clears
        // `hasPendingUpdate = false` BEFORE calling `observe()` (must clear before
        // observe() to avoid losing notifications — see performUpdate's comment).
        // If `performUpdate` starts running on the cooperative pool while the writer
        // still holds the context lock, it can clear the flag in that "between" gap.
        // A subsequent shadow `onModify` post-callback for the same write — running
        // on the writer thread immediately after lock release — then reads the
        // just-cleared flag and schedules a duplicate `performUpdate`. Deferring the
        // enqueue until after the writer's lock-held + post-callback phases ensures
        // both Apple's onChange schedule and the shadow's schedule have completed
        // their dedup against the SAME hasPendingUpdate snapshot before
        // `performUpdate` can start touching it.
        @Sendable func onObservedChange() {
            if hasBeenCancelled.value { return }
            didModify?(false)

            let shouldSchedule = hasPendingUpdate.withValue { pending in
                if pending {
                    return false
                } else {
                    pending = true
                    return true
                }
            }

            guard shouldSchedule, let performUpdate = performUpdateBox.value else { return }

            // Schedule the enqueue, choosing the most-deferred tier available.
            // The closure that actually calls `backgroundCallQueue(performUpdate)`
            // re-checks `lockHeldBackgroundCalls` AT INVOCATION TIME so that the
            // postTransactions tier (drained UNDER LOCK before the outer
            // `lockHeldBackgroundCalls` drain) still routes through the
            // lock-held deferral — otherwise the postTx-tier enqueue races
            // against the writer's outer post-callback drain.
            let enqueue: @Sendable () -> Void = {
                let tl = threadLocals
                if tl.isLockHeldBackgroundCallsScopeOpen {
                    // The array is materialised lazily: an open scope with nothing deferred
                    // yet holds `nil` (see `ThreadLocals.isLockHeldBackgroundCallsScopeOpen`).
                    if tl.lockHeldBackgroundCalls == nil { tl.lockHeldBackgroundCalls = [] }
                    tl.lockHeldBackgroundCalls!.append {
                        backgroundCallQueue(performUpdate)
                    }
                } else {
                    backgroundCallQueue(performUpdate)
                }
            }
            if threadLocals.postTransactions != nil {
                threadLocals.postTransactions!.append { _ in enqueue() }
            } else {
                enqueue()
            }
        }

        /// `initial`: the first evaluation, run inline on the reading thread. Its model reads
        /// are tracked by the shadow only, so they can't leak into an enclosing
        /// `withObservationTracking` (see `ThreadLocals.tracksModelReadsByShadowOnly`).
        @Sendable func observe(initial: Bool = false) -> T {
            // Two-pronged isolation for the memoize body against outer observers:
            //
            //   1. `usingActiveAccess(nil)` clears swift-model's `ModelAccess.$active`
            //      task-local. That alone is **not enough** — `Context.trackedRead`
            //      falls through to the model value's stamped access
            //      (`accessBox._reference?.access`), which is set by `@ObservedModel.update`
            //      at the calling view boundary. The stamped access path still fires
            //      the outer `ViewAccess.willAccess` and accumulates deps on the
            //      calling view.
            //
            //   2. `isInsideMemoizeObserve` short-circuits `ViewAccess.willAccess`
            //      (and `TestAccess` / `DebugAccessCollector` via the same dispatch)
            //      so the stamped-access fall-through becomes a no-op for the duration
            //      of `access()`. Apple's `withObservationTracking` upstream still sees
            //      every read (it uses its own task-local `_AccessList`, untouched by
            //      either of the above), so memoize's own dependency tracking is intact.
            //
            // Together these close the swift-model side of the memoize observation
            // barrier. The Apple side is nesting: Observation merges a nested
            // `withObservationTracking`'s accesses into the enclosing one. Only the
            // first observe() can be nested in a reader's tracking (a SwiftUI body,
            // an outer Observed or memoize): later ones run from performUpdate on the
            // background queue. So the first one leaves model reads to the shadow
            // (`tracksModelReadsByShadowOnly`) and nothing reaches the reader. Reads
            // of plain `@Observable` objects inside `access()` still register with
            // Apple and so still merge outward on that first call.
            //
            // Shadow gap-race detector: see the long doc-comment above the
            // `let shadow = …` declaration at the top of this branch. The
            // shadow is dispatched via `threadLocals.gapShadowCollector`
            // inside `Context.trackedRead`, registering a synchronous
            // per-(context, path) `context.onModify` subscription for every
            // accessed property. Subscriptions persist across `observe()`
            // calls via `shadow.reset { … }` semantics so writes in the
            // inter-observe gap (between previous onChange consuming itself
            // and the next observe() re-installing) are also caught.
            return shadow.reset {
                threadLocals.withValue(shadow, at: \.gapShadowCollector) {
                    withObservationTracking {
                        usingActiveAccess(nil) {
                            threadLocals.withValue(true, at: \.isInsideMemoizeObserve) {
                                threadLocals.withValue(initial, at: \.tracksModelReadsByShadowOnly) {
                                    access()
                                }
                            }
                        }
                    } onChange: {
                        // Call didModify immediately when dependency changes (for dirty tracking).
                        // onChange fires on the withObservationTracking path, which is always asynchronous,
                        // so threadLocals.forceObservation is never set here. Pass false for now;
                        // the async path uses ForceObserver + forceNext for touch propagation.
                        onObservedChange()
                    }
                }
            }
        }

        let performUpdate: @Sendable () -> Void = {
            // Guard against executing after cancellation (e.g. when the model has been
            // removed from the hierarchy). The onChange handler also checks this flag,
            // but there is a race window where:
            //   1. onChange fires and sees hasBeenCancelled=false → schedules performUpdate
            //   2. Model is deactivated → cancellable() sets hasBeenCancelled=true
            //   3. drainLoop executes the already-queued performUpdate
            // Without this guard, step 3 would call access() on a deactivated model,
            // potentially walking freed ancestor contexts (use-after-free in reduceHierarchy).
            if hasBeenCancelled.value { return }

            let (value, index) = last.withValue { last in
                last.index = last.index &+ 1

                // Clear hasPendingUpdate BEFORE observe() re-registers tracking.
                // Holding last's lock here ensures only one performUpdate runs at
                // a time, so clearing here is safe. Any mutation that fires onChange
                // during observe() will see hasPendingUpdate=false and schedule a new
                // performUpdate, which will block on last's lock until we finish.
                // Without this, the following race loses updates:
                //   1. observe() re-registers tracking
                //   2. Mutation fires the newly registered onChange
                //   3. onChange sees hasPendingUpdate=true (stale) → skips scheduling
                //   4. This performUpdate clears hasPendingUpdate → no new performUpdate
                //   5. Observer never gets the update
                hasPendingUpdate.setValue(false)

                // Signal to memoize's inner access closure that this observe() call is
                // coming from performUpdate. The closure uses this to always call produce()
                // and re-register withObservationTracking — even when isDirty=false — to
                // prevent the race where onUpdate clears isDirty before observe() runs,
                // which would cause withObservationTracking to track nothing (lost subscription).
                let v = threadLocals.withValue(true, at: \.isInsideAsyncPerformUpdate) {
                    observe()
                }
                return (v, last.index)
            }

            // update() compares value to last.value using isSame, which catches
            // any changes that happened during the gap between observations
            update(with: value, index: index)
        }
        performUpdateBox.setValue(performUpdate)

        updateInitial(with: observe(initial: true))

        // node.touch() support for the withObservationTracking path:
        // withObservationTracking's onChange fires only on actual value changes and is
        // not triggered by touch(). We register secondary onModify callbacks (via a
        // ForceObserver) that react only to force=true, set forceNext, and schedule
        // performUpdate so the observer fires even without a value change.
        // Run AFTER updateInitial so that any cache-based access() is warm and
        // does not trigger extra recomputation in memoized properties.
        let forceObserver = ForceObserver(onForce: { [weak performUpdateBox] in
            forceNext.setValue(true)
            guard let performUpdate = performUpdateBox?.value else { return }
            backgroundCallQueue(performUpdate)
        })
        usingActiveAccess(forceObserver) { _ = access() }

        return (
            cancel: {
                hasBeenCancelled.withValue { $0 = true }
                // Nil out the box so no new performUpdate can be scheduled by
                // onObservedChange, and so the box no longer retains the
                // performUpdate closure. Any already-queued performUpdate on the
                // GCD backgroundCallQueue will early-return via hasBeenCancelled
                // and release its captured references on the GCD thread alone —
                // no concurrent release from _memoizeCache.removeAll().
                performUpdateBox.setValue(nil)
                forceObserver.cancel()
                // Cancel the gap-detector shadow's persistent per-(context, path)
                // subscriptions. Sticky: an in-flight performUpdate that slipped
                // past the hasBeenCancelled check cannot re-register through its
                // shadow.reset once cancelled. See the shadow doc-comment at the
                // top of this branch for the full rationale.
                shadow.cancel()
            },
            forceNextUpdate: {
                forceNext.setValue(true)
            }
        )
    } else {
        // AccessCollector path (default, works on all OS versions and threads)
        let hasPendingUpdate = LockedValue(false)
        
        let collector = AccessCollector { collector, force in
            // Mirror the withObservationTracking path's hasBeenCancelled check: a
            // subscription firing while cancellation is racing must not schedule
            // further work into a finished consumer.
            if collector.isCancelled { return nil }

            // Call didModify immediately when dependency changes (for dirty tracking).
            // `force` is true when the change was triggered by node.touch().
            didModify?(force)
            if force {
                forceNext.setValue(true)
            }

            // Coalescing: skip if update already pending
            if useCoalescing {
                let shouldSchedule = hasPendingUpdate.withValue { pending in
                    if pending {
                        return false  // Already have pending update
                    } else {
                        pending = true
                        return true
                    }
                }

                guard shouldSchedule else { return nil }
            }

            let performUpdate: @Sendable () -> Void = {
                // Same post-cancellation guard as the withObservationTracking path:
                // a performUpdate already queued on the background call queue (or as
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
                    // Same race as the withObservationTracking path — see comment there.
                    if useCoalescing {
                        hasPendingUpdate.setValue(false)
                    }

                    // Signal to memoize's inner access closure that this access() call is coming
                    // from a coalesced performUpdate. See the withObservationTracking path for
                    // the full explanation — the same race (isDirty cleared before performUpdate's
                    // access() runs) applies here with the AccessCollector coalescing path.
                    let value = collector.reset {
                        usingActiveAccess(collector) {
                            threadLocals.withValue(true, at: \.isInsideAsyncPerformUpdate) {
                                access()
                            }
                        }
                    }

                    return (value, last.index)
                }

                update(with: value, index: index)
            }

            if useCoalescing {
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

        let value = collector.reset {
            usingActiveAccess(collector) {
                access()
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
}

private final class AccessCollector: ModelAccess, @unchecked Sendable {
    let onModify: @Sendable (AccessCollector, Bool) -> (@Sendable () -> Void)?
    let active = LockedValue<(active: [Key: @Sendable () -> Void], added: Set<Key>, cancelled: Bool)>(([:], [], false))

    struct Key: Hashable, @unchecked Sendable {
        var id: ModelID
        var path: AnyKeyPath
    }

    init(onModify: @Sendable @escaping (AccessCollector, Bool) -> (@Sendable () -> Void)?) {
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
        let cancellation = context.onModify(for: path) { finished, force in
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

/// A `ModelAccess` subclass used by the `withObservationTracking` path to support
/// `node.touch()`. Registers `onModify` callbacks for each accessed path, but only
/// invokes `onForce` when the callback is called with `force=true`. Normal writes
/// (force=false) are ignored — they are already handled by `withObservationTracking`.
private final class ForceObserver: ModelAccess, @unchecked Sendable {
    let onForce: @Sendable () -> Void
    let cancels = LockedValue<[@Sendable () -> Void]>([])

    init(onForce: @Sendable @escaping () -> Void) {
        self.onForce = onForce
        super.init(useWeakReference: false)
    }

    deinit { cancel() }

    func cancel() {
        let cs = cancels.withValueInPlace { cs in
            defer { cs = [] }
            return cs
        }
        for c in cs { c() }
    }

    override var shouldPropagateToChildren: Bool { false }

    override func willAccess<M: Model, T>(from context: Context<M>, at path: @autoclosure () -> (KeyPath<M._ModelState, T> & Sendable)) -> (() -> Void)? {
        let path = path()
        let cancellation = context.onModify(for: path) { [weak self] finished, force in
            if finished { return {} }
            guard force, let self else { return nil }
            self.onForce()
            return nil
        }
        cancels.withValueInPlace { $0.append(cancellation) }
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

