import Foundation
import CustomDump
import Dependencies
import Observation

public extension Model {
    /// Returns a stream that emits whenever state in the model or its descendants changes,
    /// with optional filtering by scope, modification kind, and model type.
    ///
    /// This is useful for cross-cutting concerns that need to react to changes in a subtree
    /// without caring about which specific property changed. Common use cases include:
    ///
    /// - **Dirty tracking**: detect unsaved changes to show a "modified" indicator
    /// - **Debounced autosave**: debounce rapid changes before persisting to disk
    /// - **Undo/redo**: use ``ModelNode/trackUndo()`` instead, which records each change as an
    ///   undoable entry and skips the changes an undo or redo itself makes
    ///
    /// ```swift
    /// func onActivate() {
    ///     // Show unsaved-changes indicator whenever anything in the form changes
    ///     node.forEach(observeModifications()) { _ in
    ///         hasUnsavedChanges = true
    ///     }
    ///
    ///     // Debounced autosave — skip environment/preference UI-state noise
    ///     node.task {
    ///         for await _ in observeModifications(kinds: .properties).debounce(for: .seconds(2)) {
    ///             await save()
    ///         }
    ///     }
    ///
    ///     // Only react to this model's own changes (not descendants)
    ///     node.forEach(observeModifications(scope: .self)) { _ in
    ///         recalculateSomething()
    ///     }
    /// }
    /// ```
    ///
    /// The stream emits once per transaction (multiple mutations inside a `node.transaction { }`
    /// produce a single emission). It finishes when the model is deactivated.
    ///
    /// - Parameters:
    ///   - scope: Which levels of the hierarchy to observe. Defaults to `[.self, .descendants]`
    ///     (the full subtree).
    ///   - kinds: Which kinds of state changes to include. Defaults to `.all`.
    ///     Use `kinds: .properties` to skip environment/preference noise when autosaving.
    ///   - predicate: An optional closure that receives the model instance that changed.
    ///     Return `true` to include the change, `false` to skip it. Useful for filtering
    ///     by model type in complex hierarchies, e.g. `{ $0 is Persistable }`.
    ///   - debug: Debug options controlling what is printed for each emission.
    ///     Only active in `DEBUG` builds. Pass `.all` or `.triggers()` to diagnose
    ///     unexpected emissions.
    ///
    /// > Note: This method is on `Model` directly (not `node`), so you call it as
    /// > `observeModifications()` from within the model, or `child.observeModifications()`
    /// > from a parent.
    func observeModifications(
        scope: ModificationScope = [.self, .descendants],
        kinds: ModificationKind = .all,
        where predicate: (@Sendable (Any) -> Bool)? = nil,
        debug: DebugOptions? = nil,
        fileID: StaticString = #fileID,
        line: UInt = #line
    ) -> AsyncStream<()> {
        guard let context = enforcedContext() else { return .finished }

        return AsyncStream { cont in
#if DEBUG
            // Capture label and printer once at setup time, not on every emission.
            let debugState: (label: String, printer: PrinterBox)? = debug.flatMap { d in
                guard d.triggers != nil else { return nil }
                let label = d.name ?? "\(String(describing: Self.self)).observeModifications(\(debugFileLocation(fileID, line)))"
                return (label, PrinterBox(d.effectivePrinter))
            }
#endif

            let cancel = context.onAnyModification { source in
                if source.isFinished {
                    cont.finish()
                    return nil
                }

                // Kind filter
                guard kinds.contains(source.kind) else { return nil }

                // Scope filter
                guard _modificationScopeAccepts(scope, depth: source.depth) else { return nil }

                // Model-type predicate
                if let predicate, let origin = source.origin {
                    guard predicate(origin.anyModel) else { return nil }
                }

#if DEBUG
                if let (label, printerBox) = debugState, let origin = source.origin {
                    let modelName = String(describing: type(of: origin.anyModel))
                    let propDesc = source.propertyDescription?()
                    let subject: String
                    if let prop = propDesc {
                        subject = "\(modelName).\(prop)"
                    } else {
                        subject = "\(modelName) (\(source.kind.description))"
                    }
                    printerBox.write("\(label): triggered by \(subject)")
                }
#endif

                return { cont.yield(()) }
            }

            cont.onTermination = { _ in cancel() }
        }
    }

}

/// Returns `true` when the given `scope` should accept a modification at `depth` levels
/// below the registered observer.
///
/// - depth 0: the context that registered the callback (`.self`)
/// - depth 1: a direct child (`.children`)
/// - depth 2+: a deeper descendant (`.descendants`)
@inline(__always)
func _modificationScopeAccepts(_ scope: ModificationScope, depth: Int) -> Bool {
    switch depth {
    case 0:  return scope.contains(.self)
    case 1:  return scope.contains(.children) || scope.contains(.descendants)
    default: return scope.contains(.descendants)
    }
}

public extension ModelNode {
    /// Caches the result of an expensive computation and automatically recomputes when dependencies change.
    ///
    /// Memoization is useful for values that depend on model state and are expensive to calculate
    /// (e.g., sorting, filtering, complex calculations). The memoized value is cached and only recomputed when
    /// the properties accessed within `produce` change.
    ///
    /// For a whole computed property, prefer ``Memoized(debug:)``, which keys the cache by the property's name.
    /// Call `memoize(for:)` directly when the key comes from arguments, for part of a function, or in
    /// generic helpers.
    ///
    /// - Parameters:
    ///   - key: A unique key identifying this memoized computation. Must be unique within the model.
    ///   - produce: A closure that computes the value. Any model properties accessed within this closure
    ///              will be automatically tracked as dependencies.
    ///
    /// - Returns: The cached value, or the result of `produce()` if not yet cached or if dependencies changed.
    ///
    /// ## Basic Usage
    ///
    /// ```swift
    /// @Model struct DataModel {
    ///     var items: [Item] = []
    ///
    ///     func items(matching query: String) -> [Item] {
    ///         node.memoize(for: query) {
    ///             items.filter { $0.name.contains(query) }
    ///         }
    ///     }
    /// }
    /// ```
    ///
    /// ## Automatic Dependency Tracking
    ///
    /// The `produce` closure is executed once on first access, and SwiftModel tracks which properties
    /// are read during execution. When any of those properties change, the cached value is invalidated
    /// and recomputed on the next access:
    ///
    /// ```swift
    /// let found = model.items(matching: "a")    // Computes and caches
    /// let again = model.items(matching: "a")    // Returns cached value (fast!)
    ///
    /// model.items.append(newItem)               // Invalidates cache
    /// let updated = model.items(matching: "a")  // Recomputes with new item
    /// ```
    ///
    /// ## Performance Characteristics
    ///
    /// - **First access**: O(n) where n is the complexity of `produce()`
    /// - **Cache hit**: O(1) with lock acquisition overhead
    /// - **After change**: marked dirty at once. The value is recomputed on the next read, and also in
    ///   the background so observers learn whether it changed; several writes in a row coalesce into
    ///   one background recompute, and `node.transaction { }` batches them explicitly.
    ///
    /// ## When to Use Memoization
    ///
    /// **Good candidates:**
    /// - Sorting/filtering large collections
    /// - Complex calculations (aggregations, statistics)
    /// - Expensive transformations (JSON parsing, formatting)
    /// - Frequently accessed computed properties
    ///
    /// **Avoid for:**
    /// - Trivial computations (simple arithmetic, property access)
    /// - Rarely accessed values
    /// - Computations with no dependencies on model state
    ///
    /// ## Forcing a Recompute
    ///
    /// The key must cover everything the value depends on that isn't model state: model properties
    /// read in `produce` are tracked, but arguments and other captured values are not. To recompute
    /// when something outside the model changed, read a counter in `produce` and increment it. The
    /// value is recomputed and observers are notified, as for any other change:
    ///
    /// ```swift
    /// var revision = 0
    ///
    /// @Memoized var catalog: [Item] {
    ///     _ = revision
    ///     return loadCatalog()
    /// }
    ///
    /// func catalogChanged() { revision += 1 }
    /// ```
    ///
    /// ## Unanchored Models
    ///
    /// The cache lives in the model's context, so a model that is not anchored (or was
    /// removed) has nothing to cache in: `memoize` then behaves as a plain computed
    /// property, calling `produce()` on every read and reporting nothing.
    ///
    /// ## Thread Safety
    ///
    /// Memoize is thread-safe and can be called from any thread. The cache is protected by locks
    /// to ensure consistency across concurrent access.
    ///
    /// ## Observation Isolation
    ///
    /// `produce` runs with the active observation context shielded — so any outer
    /// observer (a SwiftUI body's `withObservationTracking`, a `ViewAccess` from
    /// `@ObservedModel` / `ModelScope` / `$model.debug`, a debug collector, a
    /// `TestAccess`) only ever sees a dependency on the memoize *sentinel*
    /// (`\Model[memoizeKey: …]`), not on the underlying properties read inside
    /// `produce`. When a dependency changes the memoize recomputes, and the outer
    /// observer is notified only if the new value differs (per the `isSame`
    /// check on `Equatable` overloads).
    ///
    /// This isolation holds on **both** observation paths and **both** invocation
    /// branches:
    ///
    /// - **Cache miss**: `produce` runs under the memoize's `AccessCollector`
    ///   (`usingActiveAccess(collector)`) with `skipsObservationRegistrar` set, so
    ///   neither the outer `ModelAccess` nor Apple's registrar sees its reads.
    /// - **Dirty recompute**: the `isInsideMemoizeProduce` flag, which
    ///   `Context.trackedRead` and `Context.willAccessSyntheticPath` check before
    ///   firing either swift-model's `ModelAccess.willAccess` or Apple's
    ///   `registrar.access(...)`.
    ///
    /// - Note: For `Equatable` types, use the overload that accepts `isSame` to avoid recomputing
    ///         when the value hasn't actually changed.
    func memoize<T: Sendable>(for key: some Hashable&Sendable, debug: DebugOptions? = nil, produce: @Sendable @escaping () -> T) -> T {
        memoize(for: key, produce: produce, isSame: buildObservationIsSame(T.self), debug: debug)
    }

    /// Caches the result of an expensive computation with automatic duplicate detection.
    ///
    /// This overload is optimized for `Equatable` types and only triggers observer notifications
    /// when the recomputed value differs from the cached value.
    ///
    /// - Parameters:
    ///   - key: A unique key identifying this memoized computation.
    ///   - produce: A closure that computes the value.
    ///
    /// - Returns: The cached value, or the result of `produce()` if not cached or dependencies changed.
    ///
    /// ## Example: Avoiding Unnecessary Updates
    ///
    /// ```swift
    /// @Model struct SearchModel {
    ///     var query: String = ""
    ///     var items: [Item] = []
    ///
    ///     var hasResults: Bool {
    ///         node.memoize(for: "hasResults") {
    ///             !items.filter { $0.matches(query) }.isEmpty
    ///         }
    ///     }
    /// }
    ///
    /// // If query changes but results remain empty, observers are NOT notified
    /// model.query = "abc"  // hasResults: false → false (no notification)
    /// model.query = "xyz"  // hasResults: false → false (no notification)
    /// model.items = [...]  // hasResults: false → true (notification sent!)
    /// ```
    func memoize<T: Sendable&Equatable>(for key: some Hashable&Sendable, debug: DebugOptions? = nil, produce: @Sendable @escaping () -> T) -> T {
        memoize(for: key, produce: produce, isSame: buildObservationIsSame(T.self), debug: debug)
    }

    /// Caches a tuple computation with automatic duplicate detection for each element.
    ///
    /// - Parameters:
    ///   - key: A unique key identifying this memoized computation.
    ///   - produce: A closure that computes the tuple value.
    ///
    /// - Returns: The cached tuple, or the result of `produce()` if not cached or dependencies changed.
    func memoize<each T: Sendable&Equatable>(for key: some Hashable&Sendable, debug: DebugOptions? = nil, produce: @Sendable @escaping () -> (repeat each T)) -> (repeat each T) {
        memoize(for: key, produce: produce, isSame: isSame, debug: debug)
    }

    /// Caches a computation using source location as the cache key.
    ///
    /// Deprecated: the key is the call site, so a helper called with different arguments
    /// returns the first call's result, and two calls on one line share a cache. For a
    /// computed property use ``Memoized(debug:)``:
    ///
    /// ```swift
    /// @Memoized var sortedItems: [Item] {
    ///     items.sorted()
    /// }
    /// ```
    ///
    /// Anywhere else, use ``memoize(for:debug:produce:)`` with a key built from what the
    /// value depends on, such as the arguments.
    ///
    /// - Parameter produce: A closure that computes the value.
    /// - Returns: The cached value, or the result of `produce()` if not cached or dependencies changed.
    @available(*, deprecated, message: "The call-site key gives one cache per call site, not per argument. Use @Memoized on a computed property, or memoize(for:) with a key built from the arguments.")
    func memoize<T: Sendable>(fileID: StaticString = #fileID, filePath: StaticString = #filePath, line: UInt = #line, column: UInt = #column, debug: DebugOptions? = nil, produce: @Sendable @escaping () -> T) -> T {
        memoize(for: FileAndLine(fileID: fileID, filePath: filePath, line: line, column: column), debug: debug, produce: produce)
    }

    /// Caches an `Equatable` computation using source location as the cache key.
    ///
    /// Combines automatic key generation with duplicate value detection.
    ///
    /// - Parameter produce: A closure that computes the value.
    /// - Returns: The cached value, or the result of `produce()` if not cached or dependencies changed.
    @available(*, deprecated, message: "The call-site key gives one cache per call site, not per argument. Use @Memoized on a computed property, or memoize(for:) with a key built from the arguments.")
    func memoize<T: Sendable&Equatable>(fileID: StaticString = #fileID, filePath: StaticString = #filePath, line: UInt = #line, column: UInt = #column, debug: DebugOptions? = nil, produce: @Sendable @escaping () -> T) -> T {
        memoize(for: FileAndLine(fileID: fileID, filePath: filePath, line: line, column: column), debug: debug, produce: produce)
    }

    /// Caches a tuple computation using source location as the cache key.
    ///
    /// - Parameter produce: A closure that computes the tuple value.
    /// - Returns: The cached tuple, or the result of `produce()` if not cached or dependencies changed.
    @available(*, deprecated, message: "The call-site key gives one cache per call site, not per argument. Use @Memoized on a computed property, or memoize(for:) with a key built from the arguments.")
    func memoize<each T: Sendable&Equatable>(fileID: StaticString = #fileID, filePath: StaticString = #filePath, line: UInt = #line, column: UInt = #column, debug: DebugOptions? = nil, produce: @Sendable @escaping () -> (repeat each T)) -> (repeat each T) {
        memoize(for: FileAndLine(fileID: fileID, filePath: filePath, line: line, column: column), debug: debug, produce: produce)
    }

    /// Clears the cached value for a memoized computation.
    ///
    /// Deprecated: it drops the cache without notifying observers, so a view showing the value
    /// isn't told. Read a counter in the memoized body and increment it instead (see
    /// ``memoize(for:debug:produce:)``), or `touch` a property the body reads.
    ///
    /// - Parameter key: The key passed to `memoize(for:)`.
    @available(*, deprecated, message: "Reset drops the cache without notifying observers. Read a tracked counter in the memoized body and increment it, or touch a property it reads, so the value recomputes and observers update.")
    func resetMemoization(for key: some Hashable&Sendable) {
        guard let context = enforcedContext() else { return }

        let key = AnyHashableSendable(key)
        context.lock {
            context._memoizeCache[key]?.cancellable?()
            context._memoizeCache.removeValue(forKey: key)
        }
    }
}

extension Observed {
    init(access: @Sendable @escaping () -> Element, initial: Bool = true, isSame: (@Sendable (Element, Element) -> Bool)?, coalesceUpdates: Bool = false, debug: DebugOptions? = nil) {
        stream = AsyncStream { cont in
#if DEBUG
            if let debug {
                let cancel = debugObserve(
                    options: debug,
                    label: debug.name ?? "Observed",
                    access: access,
                    onUpdate: { value in cont.yield(value) }
                ) { wrappedAccess, wrappedOnUpdate in
                    let (cancellable, _) = update(initial: initial, isSame: isSame, useCoalescing: coalesceUpdates) {
                        wrappedAccess()
                    } onUpdate: { value in wrappedOnUpdate(value) }
                    return cancellable
                }
                cont.onTermination = { _ in cancel() }
            } else {
                let (cancellable, _) = update(initial: initial, isSame: isSame, useCoalescing: coalesceUpdates) {
                    access()
                } onUpdate: { value in
                    cont.yield(value)
                }
                cont.onTermination = { _ in cancellable() }
            }
#else
            let (cancellable, _) = update(initial: initial, isSame: isSame, useCoalescing: coalesceUpdates) {
                access()
            } onUpdate: { value in
                cont.yield(value)
            }
            cont.onTermination = { _ in cancellable() }
#endif
        }
    }
}

#if DEBUG
/// Test-only: called by a background memoize re-evaluation, with its model's context, just
/// before it takes the tree lock to check whether the model was torn down. A test holds the
/// re-evaluation here to stage a teardown that lands after the re-evaluation passed its
/// cancellation check (`MemoizeHazardTests`, hazard 15 in `Docs/Contributing/Memoize.md`).
let _memoizeReevaluationWillCheckTeardown = LockedValue<(@Sendable (AnyContext) -> Void)?>(nil)
#endif

private extension ModelNode {
    /// The memoize implementation. `Docs/Contributing/Memoize.md` describes how it works and
    /// lists every hazard it has to avoid, with the test that pins each one.
    ///
    /// - **Dependencies**: `update()` evaluates `produce()` under an `AccessCollector`. A
    ///   dependency change marks the entry dirty (`didModify`) and schedules a coalesced
    ///   background re-evaluation, the only place that re-registers dependencies and the
    ///   only notifier (`commit`).
    /// - **Readers**: each read registers with the reader (`willAccess` for SwiftModel's own
    ///   observers, the registrar's synthetic memoize path for Apple's). A read of a dirty
    ///   entry recomputes inline, untracked, and stores the result silently.
    func memoize<T: Sendable>(for key: some Hashable&Sendable, produce: @Sendable @escaping () -> T, isSame: (@Sendable (T, T) -> Bool)?, debug: DebugOptions? = nil) -> T {
        // Without a context memoize is what it caches: a computed property. A model that
        // was never anchored, or was removed, computes uncached and silently, as its other
        // reads do (a removed one answers from its last state).
        guard let context = _context else { return produce() }

        let key = AnyHashableSendable(key)
        // A function, not a `let`: only the two `willAccess` autoclosure arguments below use it, and
        // they evaluate it only when an observer is active (the key path costs a `_swift_getKeyPath`).
        @Sendable func path() -> KeyPath<M._ModelState, AnyHashableSendable>&Sendable { \M._ModelState[memoizeKey: key] }

        if let enclosing = threadLocals.enclosingMemoize {
            let isNew = context.lock {
                let isNew = context.memoizeDependents[key]?[enclosing.id] == nil
                context.memoizeDependents[key, default: [:]][enclosing.id] = enclosing.markDirty
                return isNew
            }
            // A reader on another context records the edge, so its teardown removes it. (Our
            // own teardown clears our edges.) If the reader is already torn down, remove it now.
            if isNew, let reader = enclosing.context, reader !== context,
               !reader.recordMemoizeRead(of: key, on: context, by: enclosing.id) {
                context.removeMemoizeDependent(key, enclosing.id)
            }
        }
        /// `produce()` with this memoize registered as the reader of any memoize it reads.
        @Sendable func produceRegisteringDependencies() -> T {
            let dependent = AnyContext.MemoizeDependent(
                id: .init(context: ObjectIdentifier(context), key: key),
                markDirty: { [weak context] in context?.markMemoizeDirty(key) },
                context: context
            )
            return threadLocals.withValue(dependent, at: \.enclosingMemoize) { produce() }
        }

#if DEBUG
        // Set up debug observation once (only on first access, when cache entry doesn't yet exist).
        // We do this before the external willAccess so that the debug collector can intercept
        // property reads inside produce() during the first update() call.
        // debugLabel and memoizeDebugSetup are only evaluated when debug is non-nil so that
        // String(describing: M.self) — which is slow — is never paid in the common no-debug path.
        let (debugPrint, debugPreviousValue, debugCollectorBox): ((@Sendable (T, T?) -> Void)?, LockedValue<T?>?, LockedValue<DebugAccessCollector?>?)
        if let debug {
            let debugLabel = debug.name ?? "\(context.typeDescription)[memoize: \"\(key.base)\"]"
            (debugPrint, debugPreviousValue, debugCollectorBox) = memoizeDebugSetup(options: debug, label: debugLabel)
        } else {
            (debugPrint, debugPreviousValue, debugCollectorBox) = (nil, nil, nil)
        }
#endif

        // External tracking: notify observers that this property is being accessed.
        // Registrar call uses _StateObserver (no Model Observable conformance needed).
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            context.willAccessSyntheticPath(context.memoizeObserverToken(key))
        }
        // ViewAccess/AccessCollector/TestAccess tracking via active access:
        _$modelContext.willAccess(at: path())?()

        // Note: `forceNextBox` and `didModifyCallback` are built lazily inside the
        // first-access branch below, not here — they're only consumed by the
        // `update()` setup on first access. Constructing them on every access
        // (a `LockedValue` allocation + a closure capture) was pure waste on the
        // common cache-hit path. See `MemoizeAccessBenchmarks`.

        // Check for cached value with dirty state. `capturedVersion` is the entry's
        // dirtyVersion at this point — a recompute below incorporates every dependency
        // change up to it, so the write-back advances cleanVersion to exactly this
        // value (a change arriving DURING produce() keeps the entry dirty). See the
        // versioning doc comment on `MemoizeCacheEntry`.
        let (cachedEntry, shouldRecompute, capturedVersion, isTornDown): (AnyContext.MemoizeCacheEntry?, Bool, UInt64, Bool) = context.lock {
            // Torn down (removed, context not yet deallocated): `onRemoval` emptied the
            // cache and cancelled its entries. Creating a new entry here would set up
            // tracking on a dead context, so compute uncached like a removed model does.
            if context.unprotectedIsDestructed {
                return (nil, false, 0, true)
            }
            guard let entry = context._memoizeCache[key] else {
                return (nil, false, 0, false)
            }
            // Stats: a read consumes the last background re-evaluation (it was not wasted),
            // and makes the reader a possible live observer.
            if entry.statsLabel != nil, entry.unreadBackgroundNanos != nil || !entry.readSinceNotification {
                context._memoizeCache[key]?.unreadBackgroundNanos = nil
                context._memoizeCache[key]?.readSinceNotification = true
            }

            // The entry stays dirty until a recompute's result is stored, so a concurrent
            // reader recomputes too rather than getting the old value as if it were fresh.
            return (entry, entry.isDirty, entry.dirtyVersion, false)
        }

        if isTornDown { return produce() }

        if let entry = cachedEntry {
            if shouldRecompute {
                // Compute fresh value (needed for immediate return).
                //
                // Unlike `update()`'s tracked evaluation — which runs `access()` under the
                // memoize's own `AccessCollector` — this synchronous recompute is reached
                // only on the dirty-cache fast path and does NOT re-track. To prevent the inner reads from leaking to
                // whatever outer observation is currently active (a SwiftUI body's
                // `withObservationTracking`, a `ViewAccess` from `$model.debug`, etc.)
                // we set `isInsideMemoizeProduce`, which `Context.trackedRead` /
                // `willAccessSyntheticPath` read to skip BOTH the swift-model
                // `ModelAccess` dispatch and Apple's `registrar.access(...)` for the
                // duration of `produce()`.
                //
                // Memoize's own dependency tracking is unaffected: the AccessCollector's
                // onModify subscriptions stay live across recomputes, and the scheduled
                // `performUpdate` re-tracks (it is not flagged).
                let statsStart = entry.statsLabel == nil ? 0 : MemoizeStats.now()
                let fresh: T = threadLocals.withValue(true, at: \.isInsideMemoizeProduce) {
                    produceRegisteringDependencies()
                }
                // Stats: a coalesced memoize's background re-evaluation is still queued and
                // will compute this again.
                if let label = entry.statsLabel, entry.isCoalesced {
                    MemoizeStats.record(.readRecompute(nanos: MemoizeStats.now() - statsStart), for: label)
                }

                if !entry.isCoalesced {
                    // Uncoalesced (`.disableMemoizeCoalescing`, tests only): store and notify
                    // through `commit`, the same path a background re-evaluation takes.
                    entry.onUpdate?(fresh, capturedVersion)
                } else {
                    // Coalesced: write the fresh value back SILENTLY — store it and advance cleanVersion to
                    // capturedVersion, but fire no observer notifications. Reads must
                    // never notify on this path: a notification fired synchronously
                    // from a read re-enters whatever machinery initiated it (a SwiftUI
                    // body evaluation, a `ModelTester` predicate evaluation under its
                    // own lock). The already-scheduled performUpdate remains the sole
                    // notifier — it recomputes (re-establishing tracking) and dedups
                    // its notification against `entry.notifiedValue`, so this silent
                    // write-back cannot swallow it.
                    //
                    // Historically this path did not write back at all: it returned
                    // `fresh` and left the stale cached value and the dirty state in
                    // place for the performUpdate to resolve. That degraded to
                    // produce-per-access whenever the performUpdate lagged (saturated
                    // cooperative pool) — every access in the starvation window found
                    // the entry dirty and produced inline. See `MemoizeThrashTests`.
                    context.lock {
                        if var freshEntry = context._memoizeCache[key], freshEntry.cleanVersion < capturedVersion {
                            freshEntry.value = fresh
                            freshEntry.cleanVersion = capturedVersion
                            context._memoizeCache[key] = freshEntry
                        }
                    }
                }

                return fresh
            }

            // Not dirty, use cached value
            return entry.value as! T
        }

        // First access: set up tracking.
        //
        // Acquire the TestAccess write lock (A) BEFORE the context hierarchy
        // lock (B), matching the canonical A→B order that
        // `Context.transaction` establishes (`acquireWriteLock()` then `lock`).
        // This block used to take B (`context.lock`) and only acquire A inside
        // the nested `context.transaction` below — i.e. B→A. A concurrent
        // `transaction` on another thread takes A→B, so the two opposite orders
        // form an AB-BA deadlock. It bites only under `.modelTesting` (the base
        // `ModelAccess.acquireWriteLock` is a no-op in production), where it
        // wedged the serial macOS package test plan: a synchronous model
        // activation running `memoize` here (holding B, awaiting A) against a
        // drain-executor model task inside `transaction` (holding A, awaiting
        // B) — captured live with `sample` on a hung xctest. Same lock-pair /
        // AB-BA family as the `reduceHierarchy` fix (#29), on the site #29 did
        // not cover. Both locks are recursive, so the nested transaction's own
        // acquireWriteLock/`lock` re-enter harmlessly.
        // Resolved THROUGH non-owning accesses (`writeLockOwner`) — the probe installed
        // by an `AccessCollector` must not terminate this chain, or this first-access takes
        // no A and a nested memoize inside `produce()` asks for A holding B. See `ModelAccess.writeLockOwner`.
        let memoizeWriteLockHolder = ModelAccess.active?.writeLockOwner ?? ModelAccess.current?.writeLockOwner
        memoizeWriteLockHolder?.acquireWriteLock()
        defer { memoizeWriteLockHolder?.releaseWriteLock() }

        // Claim the setup under the tree lock, then run it WITHOUT the lock. The first
        // `produce()` is user code of any cost, and holding the tree lock across it stalled
        // every other thread's reads of the tree: an editor's main thread spent a third of a
        // layer switch waiting on a background memoize's first evaluation. `update()` is
        // built for evaluations that race writes (`updateInitial` drops a stale initial
        // value, and the collector subscribes to each dependency as it is read, so a write during
        // the evaluation is caught), so the only thing the
        // lock still has to cover is a dependency write landing before the cache entry
        // exists: `didModifyCallback` counts those in `memoizeSetupsInProgress`, and the
        // entry starts dirty.
        let (cachedValue, isClaimed): (T?, Bool) = context.lock {
            // Double-check: another thread may have set up tracking between our nil check
            // above and acquiring the lock here.
            if let existingEntry = context._memoizeCache[key] {
                assert(existingEntry.typeID == ObjectIdentifier(T.self), "memoize key '\(key.base)' was previously used with a different type")
                return (existingEntry.value as? T, false)
            }
            if context.memoizeSetupsInProgress[key] != nil {
                return (nil, false)
            }
            context.memoizeSetupsInProgress[key] = 0
            return (nil, true)
        }
        if let cachedValue {
            return cachedValue
        }
        guard isClaimed else {
            // Another evaluation is setting this key up (on another thread, or this one
            // re-entering through `produce()`). Compute without caching or tracking, as the
            // dirty path below does.
            return threadLocals.withValue(true, at: \.isInsideMemoizeProduce) {
                produce()
            }
        }
        defer {
            context.lock {
                _ = context.memoizeSetupsInProgress.removeValue(forKey: key)
            }
        }

        do {

            // Box that will hold the `forceNextUpdate` closure returned by `update()`.
            // Used so that `didModifyCallback` can call it when a forced (touch) change
            // arrives, ensuring memoize's own update() instance bypasses isSame and
            // propagates downstream. Built here (not per-access) — only the first-access
            // `update()` setup consumes it.
            let forceNextBox = LockedValue<(@Sendable () -> Void)?>(nil)

            // Create didModify callback that marks the cache dirty (bumps dirtyVersion)
            // and, when the change is forced (e.g. via node.touch()), signals memoize's
            // update() to bypass isSame on its next run.
            let didModifyCallback: @Sendable (Bool) -> Void = { @Sendable force in
                context.markMemoizeDirty(key)
                if force {
                    forceNextBox.value?()
                }
            }

            // First access: set up tracking with didModify callback, outside the tree lock
            // (see the claim above). `memoizeWriteLockHolder` (the same `active ?? current`
            // chain `Context.transaction` uses) is held, so the test write lock is still taken
            // before the context lock.
            let (cancellable, forceNextUpdate) = { () -> (cancel: @Sendable () -> Void, forceNextUpdate: @Sendable () -> Void) in
                // Enable coalescing by default to batch multiple dependency changes during transactions
                // Can be disabled via ModelOption.disableMemoizeCoalescing for testing
                let useCoalescing = !context.options.contains(.disableMemoizeCoalescing)

                // With coalescing, a dependency change schedules a performUpdate, which is
                // then the only notifier: a dirty read writes its fresh value back silently.
                let isCoalesced = useCoalescing

                // The last value `produce()` returned, served instead of re-producing once
                // this model has been torn down (see the destructed check below).
                let lastProduced = LockedValue<T?>(nil)

                // Set by the first commit. After it, a missing entry means `resetMemoization` or
                // a teardown removed it (and cancelled this tracking), so a re-evaluation that was
                // already running must not store a new entry: nothing would keep that one fresh.
                // It must live out here, not in `onUpdate`, which runs once per evaluation.
                let hasInitialized = LockedValue(false)

                // This memoize's label in `MemoizeStats`, or nil when they are off.
                let statsLabel: String? = MemoizeStats.isEnabled || context.options.contains(.memoizeStats)
                    ? "\(context.typeDescription).\(key.base)"
                    : nil

                /// Stores a produced value and notifies observers if it changed. `version` is the
                /// entry's `dirtyVersion` captured before that value's `produce()` ran.
                ///
                /// Called by `update()` for the first evaluation and every background
                /// re-evaluation, and (as `entry.onUpdate`) by a dirty read in uncoalesced mode.
                /// `backgroundNanos` is the `produce()` time of a background re-evaluation, for
                /// `MemoizeStats`; nil for any other evaluation, or when stats are off.
                @Sendable func commit(_ value: T, version: UInt64, backgroundNanos: UInt64? = nil) {
                    var postLockCallbacks: [() -> Void] = []

                    context.lock {
                        let entry = context._memoizeCache[key]

                        // Once the entry was removed (by resetMemoization, or by a teardown that
                        // cancelled this tracking), don't create one: nothing would keep it fresh.
                        // A teardown can also land during the first evaluation, which runs
                        // without the lock, before any entry exists.
                        if (hasInitialized.value && entry == nil) || context.unprotectedIsDestructed {
                            return
                        }
                        hasInitialized.setValue(true)

                        if let statsLabel {
                            if entry == nil {
                                MemoizeStats.record(.first, for: statsLabel)
                            } else if let backgroundNanos {
                                MemoizeStats.record(.background(nanos: backgroundNanos), for: statsLabel)
                                if entry?.readSinceNotification == false {
                                    MemoizeStats.record(.unobserved(nanos: backgroundNanos), for: statsLabel)
                                }
                            }
                        }

                        // Dedup against the last value observers were NOTIFIED about, not the
                        // cached `value`: a dirty read writes its fresh value back silently, and
                        // comparing against that would swallow the notification observers still
                        // need. A forced change (`touch()`) always notifies.
                        if let isSame, let prevNotified = entry?.notifiedValue as? T,
                           !threadLocals.forceObservation, isSame(value, prevNotified) {
                            // Unchanged, but this evaluation still incorporates every dependency
                            // change up to `version`: mark those clean, or the entry would stay
                            // dirty and every read would run produce() again.
                            if var entry {
                                if entry.cleanVersion < version {
                                    entry.value = value
                                    entry.cleanVersion = version
                                }
                                entry.unreadBackgroundNanos = backgroundNanos
                                context._memoizeCache[key] = entry
                            }
                            return
                        }

                        // Value commits are last-writer-wins: a produce's value reflects the state
                        // read during its produce window, which can be fresher than its version
                        // suggests (an untracked write in the re-tracking gap moves state without
                        // bumping dirtyVersion). Versions only bound which dependency changes the
                        // dirty state may clear: advancing cleanVersion to exactly `version` leaves
                        // the entry dirty if a write landed during produce() (dirtyVersion is
                        // carried over untouched). See `MemoizeHazardTests` and `MemoizeThrashTests`.
                        context._memoizeCache[key] = AnyContext.MemoizeCacheEntry(
                            value: value,
                            cancellable: entry?.cancellable,
                            // A new entry inherits the dependency changes counted while the
                            // first evaluation ran without the lock, so it starts dirty.
                            dirtyVersion: entry?.dirtyVersion ?? context.memoizeSetupsInProgress[key] ?? 0,
                            cleanVersion: max(entry?.cleanVersion ?? 0, version),
                            notifiedValue: value,
                            onUpdate: { anyValue, version in commit(anyValue as! T, version: version) },
                            isCoalesced: isCoalesced,
                            typeID: ObjectIdentifier(T.self),
                            statsLabel: statsLabel,
                            unreadBackgroundNanos: backgroundNanos
                        )
                        // Observers are notified below (not on the first commit, which has
                        // none); they stay live only if they read again.
                        if entry != nil {
                            context._memoizeCache[key]?.readSinceNotification = false
                        }

                        // The first commit has no observers to tell.
                        if entry != nil {
                            context.onPostTransaction(callbacks: &postLockCallbacks) { callbacks in
                                if let modifyCallbacks = context.modifyCallbacks[path()] {
                                    for callback in modifyCallbacks.values {
                                        if let postCallback = callback(false, false) {
                                            callbacks.append(postCallback)
                                        }
                                    }
                                }

                                if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
                                    callbacks.append {
                                        context.invokeDidModifySyntheticPath(context.memoizeObserverToken(key))
                                    }
                                }
                            }
                        }
                    }

                    for callback in postLockCallbacks { callback() }

#if DEBUG
                    // Print the change, skipping the first value (nothing to compare it with).
                    if let debugPrint, let debugPreviousValue {
                        let previous = debugPreviousValue.withValue { previous -> T? in
                            defer { previous = value }
                            return previous
                        }
                        if let previous {
                            debugPrint(value, previous)
                        }
                    }
#endif
                }

                return update(
                    initial: true,
                    isSame: nil,
                    useCoalescing: useCoalescing,
                    didModify: didModifyCallback
                ) { @Sendable () -> (value: T, version: UInt64, backgroundNanos: UInt64?) in
                    // The produced value travels with the entry's dirtyVersion captured
                    // BEFORE produce() runs, so onUpdate can advance cleanVersion to
                    // exactly the dependency-change signals this produce incorporates —
                    // a signal arriving DURING produce() keeps the entry dirty. The
                    // version must travel with the value (not via a shared box):
                    // a subsequent performUpdate's capture could otherwise overwrite
                    // the box before this run's onUpdate reads it, marking a stale
                    // value clean at a version it doesn't incorporate.
                    //
                    // When called from a coalesced performUpdate: always call produce() so that
                    // dependency tracking is re-registered.
                    //
                    // Race this fixes: onUpdate() can clear the dirty state before a
                    // subsequently-scheduled performUpdate's access() runs (backgroundCall
                    // executes concurrently with mutations on Swift's cooperative thread
                    // pool). If we short-circuit to the cached value, the AccessCollector
                    // sees no reads, drops every subscription, and the memoize is silently
                    // stale for all remaining mutations.
                    //
                    // We detect "called from coalesced performUpdate" via
                    // threadLocals.isInsideAsyncPerformUpdate, set to true only around the
                    // performUpdate's access() call. This avoids spurious extra computes from
                    // other access() call sites (initial registration,
                    // dirty-path sync reads).
#if DEBUG
                    if threadLocals.isInsideAsyncPerformUpdate, let hook = _memoizeReevaluationWillCheckTeardown.value {
                        hook(context)
                    }
#endif
                    let (entry, version, isTornDown): (AnyContext.MemoizeCacheEntry?, UInt64, Bool) = context.lock {
                        let entry = context._memoizeCache[key]
                        return (entry, entry?.dirtyVersion ?? 0, context.unprotectedIsDestructed)
                    }
                    // Torn down: never run the producer on a removed model. A teardown
                    // cuts parent links before it destructs a model and cancels its
                    // memoizes, and the parent-link change wakes memoizes that read
                    // ancestors. A re-evaluation already scheduled past the cancellation
                    // check blocks on `context.lock` above until the cascade finishes,
                    // and would then run `produce()` on a model with no ancestors — e.g.
                    // falling back to a fresh, never-anchored model and calling memoize on
                    // it, reporting "unanchored model node" unattributed to any test. The
                    // result would be discarded anyway (the cache is gone), so serve the
                    // last produced value.
                    if isTornDown, let last = lastProduced.value {
                        return (last, version, nil)
                    }
                    if !threadLocals.isInsideAsyncPerformUpdate, let entry = entry, !entry.isDirty {
                        return (entry.value as! T, version, nil)
                    }
                    // An evaluation that sets up tracking must register what it reads, even when
                    // an outer memoize's dirty recompute is what first reached this memoize.
                    // Otherwise this memoize would have no dependencies and stay stale for good.
                    let isBackground = statsLabel != nil && threadLocals.isInsideAsyncPerformUpdate
                    let statsStart = isBackground ? MemoizeStats.now() : 0
                    let value = threadLocals.withValue(false, at: \.isInsideMemoizeProduce) {
                        produceRegisteringDependencies()
                    }
                    lastProduced.setValue(value)
                    return (value, version, isBackground ? MemoizeStats.now() - statsStart : nil)
                } onUpdate: { @Sendable produced in
                    commit(produced.value, version: produced.version, backgroundNanos: produced.backgroundNanos)
                }
            }()

            // Wire up the forceNext box so that didModifyCallback can signal memoize's update()
            // to bypass isSame when a forced (touch) change arrives.
            forceNextBox.setValue(forceNextUpdate)

#if DEBUG
            // Register debug subscriptions for trigger tracking.
            // We run produce() through the DebugAccessCollector separately (after update() has
            // already run produce() via the AccessCollector) so that both collectors register
            // onModify callbacks for the same set of dependencies.
            // Like the tracked evaluation, this one must not reach the registrar: a reader's
            // own `withObservationTracking` would take the memoize's inputs as its own.
            if let collector = debugCollectorBox?.value {
                _ = usingActiveAccess(collector) {
                    threadLocals.withValue(true, at: \.skipsObservationRegistrar) { produce() }
                }
            }
#endif

            // Hand the entry its cancellable. There may be no entry: produce() called
            // resetMemoization, or the model was torn down during this first evaluation. Then
            // nothing else will cancel this tracking, so cancel it here, and compute uncached.
            let (hasEntry, value): (Bool, T?) = context.lock {
                guard var entry = context._memoizeCache[key] else { return (false, nil) }
                entry.cancellable = cancellable
                context._memoizeCache[key] = entry
                return (true, entry.value as? T)
            }
            if !hasEntry {
                cancellable()
            }
            return value ?? produce()
        }
    }
}

private extension Model {
    subscript<Value: Sendable>(memoizeKey key: some Hashable&Sendable) -> Value {
        context!.lock {
            context!._memoizeCache[AnyHashableSendable(key)]?.value as! Value
        }
    }
}

