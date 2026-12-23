@preconcurrency import Foundation
import Dependencies
import ConcurrencyExtras

// MARK: - Context storage keys for undo state

/// Guards against calling `trackUndo` more than once per context.
private let _isTrackingUndoStorage = ContextStorage<Bool>(defaultValue: false, isSystemStorage: true)

/// The shared `UndoCoalescer` for a context. Stored directly on the context to avoid
/// the ObjectIdentifier address-reuse bug that occurs with global static dictionaries.
private let _undoCoalescerStorage = ContextStorage<UndoCoalescer?>(defaultValue: nil, isSystemStorage: true)

// MARK: - ModelNode.trackUndo

public extension ModelNode {
    /// Registers all tracked properties of this model for undo/redo tracking.
    ///
    /// Each property is tracked independently. When a property changes, a
    /// ``ModelUndoEntry`` is pushed onto the ``ModelUndoSystem`` dependency's
    /// backend. Multiple property changes within a single `node.transaction {}`
    /// are coalesced into one entry. Changes caused by a restore are not
    /// re-recorded, preventing infinite loops.
    ///
    /// ```swift
    /// func onActivate() {
    ///     node.trackUndo()  // tracks all model properties
    /// }
    /// ```
    ///
    /// Each model is responsible for its own properties. Child models that
    /// should participate in undo must call `trackUndo` in their own `onActivate`.
    func trackUndo() {
        guard let context = enforcedContext() else { return }
        guard !context[_isTrackingUndoStorage] else {
            reportIssue("trackUndo() has already been called for \(modelTypeName(M.self)). Call it only once in onActivate().")
            return
        }
        let undoSystem: ModelUndoSystem = self[dynamicMember: \.undoSystem]
        let modelContext = _$modelContext
        beginUndoTracking(context: context, undoSystem: undoSystem) {
            var visitor = InstallUndoVisitor(context: context, undoSystem: undoSystem, modelContext: modelContext, only: nil)
            context._modelSeed.visit(with: &visitor, includeSelf: false)
        }
    }

    /// Registers one or more writable key paths for undo/redo tracking.
    ///
    /// When any of the listed properties changes, a ``ModelUndoEntry`` is pushed
    /// onto the ``ModelUndoSystem`` dependency's backend. Multiple property
    /// changes within a single `node.transaction {}` are coalesced into one entry.
    /// Changes caused by a restore are not re-recorded, preventing infinite loops.
    ///
    /// Each model is responsible for its own properties — child models that
    /// should participate in undo must call `trackUndo` in their own `onActivate`.
    ///
    /// ```swift
    /// func onActivate() {
    ///     // Only \.items participates in undo; \.newItemTitle is excluded.
    ///     node.trackUndo(\.items)
    /// }
    /// ```
    func trackUndo<each PathValue: Sendable>(
        _ paths: repeat WritableKeyPath<M, each PathValue> & Sendable
    ) {
        guard let context = enforcedContext() else { return }
        guard !context[_isTrackingUndoStorage] else {
            reportIssue("trackUndo() has already been called for \(modelTypeName(M.self)). Call it only once in onActivate().")
            return
        }
        let undoSystem: ModelUndoSystem = self[dynamicMember: \.undoSystem]

        // The user-provided paths are computed properties (e.g. \.items), but the @Model
        // macro generates accessors that read/write private backing storage (e.g. \._items).
        // We need the backing paths to register onModify callbacks correctly.
        //
        // Strategy: read each path on the LIVE model while a BackingPathCollector is installed
        // as the active ModelAccess. The live model routes reads through Context.subscript._read,
        // which calls willAccess(model, at: backingPath) before yielding. Frozen copies bypass
        // the Context machinery entirely and never fire willAccess.
        let collector = BackingPathCollector<M>()
        usingActiveAccess(collector) {
            func collect<PV>(_ path: WritableKeyPath<M, PV> & Sendable) {
                _ = context.model[keyPath: path]
            }
            repeat collect(each paths)
        }
        nonisolated(unsafe) let trackedBackingPaths = collector.paths

        let modelContext = _$modelContext
        beginUndoTracking(context: context, undoSystem: undoSystem) {
            var visitor = InstallUndoVisitor(context: context, undoSystem: undoSystem, modelContext: modelContext, only: trackedBackingPaths)
            context._modelSeed.visit(with: &visitor, includeSelf: false)
        }
    }

    /// Registers all tracked properties **except** the listed ones for undo/redo tracking.
    ///
    /// > Deprecated: Mark the property `@ModelExcluded(.undo)` on the model instead and call
    /// > `trackUndo()`. The exclusion then lives next to the property, applies to every
    /// > instance and cannot be forgotten.
    ///
    /// ```swift
    /// @ModelExcluded(.undo) var draftText = ""
    /// func onActivate() { node.trackUndo() }
    /// ```
    @available(*, deprecated, message: "Mark the property `@ModelExcluded(.undo)` on the model and call `trackUndo()` instead.")
    func trackUndo<each PathValue: Sendable>(
        excluding paths: repeat WritableKeyPath<M, each PathValue> & Sendable
    ) {
        _trackUndo(excluding: repeat each paths)
    }

    /// The implementation behind the deprecated `trackUndo(excluding:)`, kept callable without a
    /// deprecation warning for the framework's own tests of the legacy behaviour.
    internal func _trackUndo<each PathValue: Sendable>(
        excluding paths: repeat WritableKeyPath<M, each PathValue> & Sendable
    ) {
        guard let context = enforcedContext() else { return }
        guard !context[_isTrackingUndoStorage] else {
            reportIssue("trackUndo() has already been called for \(modelTypeName(M.self)). Call it only once in onActivate().")
            return
        }
        let undoSystem: ModelUndoSystem = self[dynamicMember: \.undoSystem]

        let collector = BackingPathCollector<M>()
        usingActiveAccess(collector) {
            func collect<PV>(_ path: WritableKeyPath<M, PV> & Sendable) {
                _ = context.model[keyPath: path]
            }
            repeat collect(each paths)
        }
        nonisolated(unsafe) let excludedBackingPaths = collector.paths

        let modelContext = _$modelContext
        beginUndoTracking(context: context, undoSystem: undoSystem) {
            var visitor = InstallUndoVisitor(context: context, undoSystem: undoSystem, modelContext: modelContext, excluding: excludedBackingPaths)
            context._modelSeed.visit(with: &visitor, includeSelf: false)
        }
    }
}

/// Marks `context` as tracking undo and runs `install` now if the undo system has a
/// backend, or else once a backend is first set. Undo history starts at that point.
/// Entries go to whichever backend is current when they are pushed (see `UndoCoalescer`).
private func beginUndoTracking<M: Model>(context: Context<M>, undoSystem: ModelUndoSystem, install: @escaping @Sendable () -> Void) {
    context[_isTrackingUndoStorage] = true
    if withUntrackedModelReads({ undoSystem.backend }) != nil {
        install()
        return
    }
    let isInstalled = LockIsolated(false)
    let stopWatching = undoSystem._onBackendChange { backend in
        guard backend != nil, context.lifetime == .active else { return }
        let shouldInstall = isInstalled.withValue { installed in
            defer { installed = true }
            return !installed
        }
        if shouldInstall { install() }
    }
    _ = AnyCancellable(cancellations: context.cancellations, onCancel: stopWatching)
}

// MARK: - InstallUndoVisitor

/// Visits each field of a model and installs a per-property `onModify` undo callback.
///
/// The visitor is used by all `trackUndo` variants:
/// - `only == nil, excluding == nil`:  install for all fields (zero-arg `trackUndo()`)
/// - `only != nil`:                    install only for fields whose backing path is in `only`
/// - `excluding != nil`:               install for all fields except those in `excluding`
private struct InstallUndoVisitor<M: Model>: _ModelVisitor {
    typealias State = M

    // Opt into `_ModelState`-level witness-table dispatch from `_ContainerVisitor`. See
    // `_ModelVisitor._isModelStateVisitor` for why this replaced the old `as? any _ModelStateVisitor`.
    var _isModelStateVisitor: Bool { true }

    let context: Context<M>
    let undoSystem: ModelUndoSystem
    let modelContext: _ModelContext<M>
    // When non-nil, only these backing state paths are installed.
    nonisolated(unsafe) let only: Set<PartialKeyPath<M._ModelState>>?
    // When non-nil, skip these backing state paths (all-except variant).
    nonisolated(unsafe) let excluding: Set<PartialKeyPath<M._ModelState>>?

    init(context: Context<M>, undoSystem: ModelUndoSystem, modelContext: _ModelContext<M>,
         only: Set<PartialKeyPath<M._ModelState>>?) {
        self.context = context
        self.undoSystem = undoSystem
        self.modelContext = modelContext
        self.only = only
        self.excluding = nil
    }

    init(context: Context<M>, undoSystem: ModelUndoSystem, modelContext: _ModelContext<M>,
         excluding: Set<PartialKeyPath<M._ModelState>>) {
        self.context = context
        self.undoSystem = undoSystem
        self.modelContext = modelContext
        self.only = nil
        self.excluding = excluding
    }

    private func shouldInstall(statePath: PartialKeyPath<M._ModelState>) -> Bool {
        if let only { return only.contains(statePath) }
        if let excluding { return !excluding.contains(statePath) }
        return true
    }

    mutating func _visitModelStatePath<N: Model, T>(_ statePath: WritableKeyPath<N._ModelState, T>, forState _: N.Type) {
        // _ContainerVisitor always calls with N == M (V.State == the model this visitor was
        // created for), so the unsafeDowncast from WritableKeyPath<N._ModelState, T> to
        // WritableKeyPath<M._ModelState, T> is safe.
        let typedPath = unsafeDowncast(statePath, to: WritableKeyPath<M._ModelState, T>.self)
        guard shouldInstall(statePath: typedPath) else { return }
        // Model/ModelContainer-typed properties need initialCopy so restored values can be
        // re-anchored by the context assignment path (frozenCopy would be rejected by the setter).
        let useInitialCopy = T.self is any Model.Type || T.self is any ModelContainer.Type
        installPropertyUndoUnchecked(statePath: typedPath, context: context, undoSystem: undoSystem, modelContext: modelContext, useInitialCopy: useInitialCopy)
    }

    // Private properties are recorded like any other: privacy is about what a test asserts on,
    // not about what the user can undo. A property marked `@ModelExcluded(.undo)` is skipped
    // unless `trackUndo(\.x)` names it explicitly: an explicit "only these" list is the
    // stronger statement.
    mutating func _visitModelStatePath<N: Model, T>(_ statePath: WritableKeyPath<N._ModelState, T>, forState: N.Type, visibility: PropertyVisibility) {
        guard only != nil || !visibility.exclusions.contains(.undo) else { return }
        _visitModelStatePath(statePath, forState: forState)
    }

    mutating func _visitModelExistentialStatePath<N: Model, T>(_ statePath: WritableKeyPath<N._ModelState, T>, forState: N.Type, visibility: PropertyVisibility) {
        guard only != nil || !visibility.exclusions.contains(.undo) else { return }
        _visitModelExistentialStatePath(statePath, forState: forState)
    }

    mutating func _visitModelExistentialStatePath<N: Model, T>(_ statePath: WritableKeyPath<N._ModelState, T>, forState _: N.Type) {
        let typedPath = unsafeDowncast(statePath, to: WritableKeyPath<M._ModelState, T>.self)
        guard shouldInstall(statePath: typedPath) else { return }
        installPropertyUndoUnchecked(statePath: typedPath, context: context, undoSystem: undoSystem, modelContext: modelContext, isExistential: true)
    }
}

// MARK: - Per-property undo installation

/// Installs a single `onModify` undo callback for a typed backing path.
///
/// `T` is treated as Sendable via `nonisolated(unsafe)` — valid because all `@Model`
/// stored properties must be Sendable in practice (the macro enforces this).
///
/// When the property at `path` changes:
/// 1. The old value (captured in `baseline`) and a restore closure are handed to the
///    shared ``UndoCoalescer`` for this context.
/// 2. The coalescer merges all property changes that occur within one transaction
///    into a single ``ModelUndoEntry`` pushed to the backend.
private func installPropertyUndoUnchecked<M: Model, T>(
    statePath: WritableKeyPath<M._ModelState, T>,
    context: Context<M>,
    undoSystem: ModelUndoSystem,
    modelContext: _ModelContext<M>,
    useInitialCopy: Bool = false,
    isExistential: Bool = false
) {
    // All @Model stored properties are Sendable in practice (the macro enforces this).
    // We use nonisolated(unsafe) / unsafeBitCast to satisfy the Swift concurrency checker
    // without adding a T: Sendable constraint that the _ModelVisitor protocol cannot provide.
    let sendableStatePath = unsafeBitCast(statePath, to: (WritableKeyPath<M._ModelState, T> & Sendable).self)

    // One coalescer is shared across all properties registered for the same context.
    let coalescer = UndoCoalescer.forContext(context, undoSystem: undoSystem)

    // Per-property baseline: last committed value, used to build undo entries.
    // Wrapped in a class box so @Sendable closures can capture it without a T: Sendable constraint.
    // For Model/ModelContainer typed properties we use initialCopy (not frozenCopy) so that
    // restored values can be re-anchored by the context assignment path. Frozen copies are
    // rejected by the setter ("A removed model, or a frozen snapshot of one, can't be stored …").
    // An `any` existential property snapshots the models it holds (one, or a collection of
    // them) as initial copies, as a model property would, so a restore can re-anchor them.
    @Sendable func snapshot(_ value: T) -> T {
        if isExistential, existentialHoldsModels(value) {
            return _ExistentialChild(value: value).initialCopy.value
        }
        return snapshotValue(value, useInitialCopy: useInitialCopy)
    }
    // `_modelSeed` reads the live state directly, so the read itself needs the tree's lock.
    // (`snapshot` then copies each model in the value under that model's own lock.)
    @Sendable func currentSnapshot() -> T {
        nonisolated(unsafe) let value = context.lock { context._modelSeed[keyPath: M._modelStateKeyPath][keyPath: sendableStatePath] }
        return snapshot(value)
    }
    let baseline = LockedSendableBox(currentSnapshot())
    // Compose M-level path for Model/ModelContainer restore (triggers updateContext for re-anchoring).
    let mPath = M._modelStateKeyPath.appending(path: statePath) as WritableKeyPath<M, T>
    let sendableMPath = unsafeBitCast(mPath, to: (WritableKeyPath<M, T> & Sendable).self)

    let cancel = context.onModify(for: sendableStatePath) { hasEnded, _ in
        guard !hasEnded else { return nil }
        guard !threadLocals.isRestoringState else { return nil }

        let oldValue = baseline.value
        let newValue = currentSnapshot()
        guard !areEqual(oldValue, newValue) else { return nil }

        // Builds a closure that writes `value` back into the live model.
        // For scalar properties: uses context.stateTransaction directly (fires notifications with
        // the correct M._ModelState path so modifyCallbacksStore lookups succeed).
        // For Model/ModelContainer properties: uses modelContext.transaction(with:at:statePath:)
        // to trigger the full write path including updateContext for child re-anchoring.
        //
        // We run the transaction under `usingAccess(rootAccess)` where `rootAccess` is the
        // ModelAccess registered on the root model (e.g. TestAccess in tests). Without this,
        // `ModelAccess.current` and `ModelAccess.active` are both nil during undo, so
        // TestAccess.lastState is never updated and the tester's exhaustion check fails.
        @Sendable func makeRestore(value: T) -> @Sendable () -> Void {
            nonisolated(unsafe) let v = value
            return {
                // Skip if the model has been destructed (e.g. item removed from parent array).
                guard context.lifetime == .active else { return }
                // Propagate the root TestAccess (if any) so that didModify notifications
                // fire correctly during restore. TestAccess is registered on the root
                // context's `modelAccess`; child contexts have no TestAccess.
                let rootAccess = context.rootParent.modelAccess
                usingAccess(rootAccess) {
                    threadLocals.withValue(true, at: \.isRestoringState) {
                        if isExistential {
                            // The existential write path reconciles a child the value holds
                            // (removes the current one, re-anchors the restored one).
                            guard let index = context.lock({ context.trackedIndex(of: sendableStatePath) }) else { return }
                            modelContext._source[existentialWrite: index, access: .init(), get: { $0[keyPath: sendableStatePath] }, set: { $0[keyPath: sendableStatePath] = $1 }, path: sendableStatePath] = v
                        } else if useInitialCopy {
                            // Model/ModelContainer: go through the full write path so that
                            // updateContext fires and child contexts are properly re-anchored.
                            if let ctx = ModelNode(_$modelContext: modelContext)._context {
                                modelContext.transaction(with: ctx.model, at: sendableMPath, statePath: sendableStatePath, modify: { $0 = v }, isSame: nil)
                            }
                        } else {
                            // Scalar: write directly via stateTransaction to avoid the _isLive
                            // bypass and ensure modifyCallbacksStore callbacks fire.
                            context.stateTransaction(at: sendableStatePath, isSame: { _, _ in false }, accessBox: .init(), modify: { $0 = v })
                        }
                    }
                }
                baseline.value = v
            }
        }

        // captureReverse: reads the current live value and returns a restore closure for it.
        // Guards against the context having been destructed (e.g. the item was removed from
        // its parent array and then re-added via undo — the old context is gone).
        let captureCurrentReverse: @Sendable () -> @Sendable () -> Void = {
            guard context.lifetime == .active else {
                // Context is gone — return a no-op restore.
                return {}
            }
            let currentValue = currentSnapshot()
            return makeRestore(value: currentValue)
        }

        let restore = makeRestore(value: oldValue)

        return {
            baseline.value = newValue
            coalescer.add(restore: restore, captureReverse: captureCurrentReverse)
        }
    }
    _ = AnyCancellable(cancellations: context.cancellations, onCancel: cancel)
}

/// Returns a snapshot of `value` suitable for undo baseline/restore storage.
///
/// - `useInitialCopy == true` (Model/ModelContainer properties): returns `initialCopy`, which
///   creates a fresh `Reference` that can be re-anchored by the context assignment path during
///   restore. `frozenCopy` would produce values rejected by the setter.
/// - `useInitialCopy == false` (plain value types): returns `frozenCopy`, which freezes any
///   nested `ModelContainer` trees so they are safe to capture in closures.
private func snapshotValue<T>(_ value: T, useInitialCopy: Bool) -> T {
    if useInitialCopy, let container = value as? any ModelContainer {
        return container.initialCopy as! T
    }
    return frozenCopy(value)
}

/// A locked class box for the per-property undo baseline. The value is read from `onModify`
/// callbacks (which run while the model's context lock is held) and written from restore
/// closures and postLock callbacks that run outside that lock, so every access must go
/// through the box's own lock to avoid torn values / ARC races on arbitrary `T`.
///
/// Lock ordering: the box's critical sections are leaf-level — a plain read or write with
/// no callbacks inside — so this lock is never held while acquiring the context/hierarchy
/// lock and no ordering cycle is possible.
///
/// `@unchecked Sendable` also stands in for a `T: Sendable` constraint that the
/// _ModelVisitor protocol cannot provide; all @Model stored properties are Sendable in
/// practice (the macro enforces this).
private final class LockedSendableBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    var value: T {
        get { lock { _value } }
        set { lock { _value = newValue } }
    }

    init(_ value: T) { self._value = value }
}

// MARK: - UndoCoalescer

/// Collects all property-change restore closures that arrive during a single transaction
/// (one `postLockCallbacks` flush) and merges them into a single ``ModelUndoEntry``.
///
/// One coalescer is shared per context. When the first property change
/// arrives in a batch, the coalescer registers a flush callback via `context.onPostTransaction`;
/// subsequent changes in the same batch append to the accumulator. The flush runs after all
/// per-property callbacks have fired, building and pushing one merged entry.
private final class UndoCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    // Resolved at each flush, so entries go to the backend that is current then.
    private let undoSystem: ModelUndoSystem
    // Accumulated restore/captureReverse pairs for the current transaction batch.
    private var pending: [PendingChange] = []
    private var isFlushScheduled = false

    struct PendingChange {
        let restore: @Sendable () -> Void
        let captureReverse: @Sendable () -> @Sendable () -> Void
    }

    init(undoSystem: ModelUndoSystem) {
        self.undoSystem = undoSystem
    }

    // MARK: - Shared instance lookup

    // The coalescer is stored directly on the context to avoid the ObjectIdentifier
    // address-reuse bug: two concurrent tests can allocate Context<M> at the same memory
    // address, causing a global-dict lookup keyed by ObjectIdentifier to return the wrong
    // (still-live) coalescer from the other test and push undo entries to the wrong backend.
    static func forContext<M: Model>(_ context: Context<M>, undoSystem: ModelUndoSystem) -> UndoCoalescer {
        return context.lock {
            if let existing = context[_undoCoalescerStorage] {
                return existing
            }
            let new = UndoCoalescer(undoSystem: undoSystem)
            context[_undoCoalescerStorage] = new
            return new
        }
    }

    // MARK: - Accumulation

    /// Called from each per-property `onModify` postLockCallback.
    func add(restore: @escaping @Sendable () -> Void, captureReverse: @escaping @Sendable () -> @Sendable () -> Void) {
        lock {
            pending.append(PendingChange(restore: restore, captureReverse: captureReverse))
        }
        scheduleFlushIfNeeded()
    }

    private func scheduleFlushIfNeeded() {
        // Register the flush to run at the end of the current postLockCallbacks pass.
        // onPostTransaction is called from within postLockCallbacks, so if postTransactions
        // is already being drained, this append runs after all current callbacks.
        //
        // We use a simple flag to avoid registering the flush closure more than once per batch.
        let shouldSchedule = lock {
            guard !isFlushScheduled else { return false }
            isFlushScheduled = true
            return true
        }
        guard shouldSchedule else { return }

        // If we're inside a postLockCallbacks pass (signalled by postLockFlushes being non-nil),
        // append the flush to run AFTER all per-property onModify callbacks for the transaction
        // have completed. This ensures that multi-property transactions produce one merged entry.
        // Outside postLockCallbacks (e.g. from a background thread or directly from user code),
        // flush synchronously.
        if threadLocals.postLockFlushes != nil {
            threadLocals.postLockFlushes!.append { [weak self] in self?.flush() }
        } else {
            flush()
        }
    }

    private func flush() {
        let changes = lock {
            defer {
                pending.removeAll()
                isFlushScheduled = false
            }
            return pending
        }
        guard !changes.isEmpty else { return }
        // No backend (it was set to nil): the change is not recorded.
        guard let backend = withUntrackedModelReads({ undoSystem.backend }) else { return }

        let entry = makeEntry(for: changes)
        backend.push(entry)
    }

    private func makeEntry(for changes: [PendingChange]) -> ModelUndoEntry {
        makeEntryFromRestores(
            applyRestores: changes.map { $0.restore },
            captureReverses: changes.map { $0.captureReverse }
        )
    }

    private func makeEntryFromRestores(
        applyRestores: [@Sendable () -> Void],
        captureReverses: [@Sendable () -> @Sendable () -> Void]
    ) -> ModelUndoEntry {
        ModelUndoEntry(
            apply: {
                for restore in applyRestores { restore() }
            },
            captureReverse: { [self] in
                // Capture current live values for all changed properties to build the reverse entry.
                let reverseRestores = captureReverses.map { $0() }
                // The reverse entry's captureReverse re-captures at that future point in time.
                return self.makeEntryFromRestores(applyRestores: reverseRestores, captureReverses: captureReverses)
            }
        )
    }
}

// MARK: - Equality helper

/// Returns `true` when both values are `Equatable` and compare equal.
/// Returns `false` for non-Equatable types so the caller always treats them as changed.
private func areEqual<T>(_ lhs: T, _ rhs: T) -> Bool {
    func openEquatable<E: Equatable>(_ l: E, _ r: Any) -> Bool {
        (r as? E).map { l == $0 } ?? false
    }
    if let l = lhs as? any Equatable {
        return openEquatable(l, rhs)
    }
    return false
}

// MARK: - Backing path collector

/// A `ModelAccess` subclass that intercepts `willAccess` callbacks to collect the
/// backing key paths accessed when reading a model's properties.
///
/// Used by `trackUndo(_ paths:)` and `trackUndo(excluding:)` to map user-provided
/// computed key paths (e.g. `\.items`) to the private backing storage paths (e.g. `\._items`)
/// generated by the `@Model` macro. Must be installed via `usingActiveAccess` while
/// reading from the LIVE model — frozen copies bypass `Context` and never fire `willAccess`.
final class BackingPathCollector<M: Model>: ModelAccess, @unchecked Sendable {
    private(set) var paths: Set<PartialKeyPath<M._ModelState>> = []

    init() {
        super.init(useWeakReference: false)
    }

    override func willAccess<N: Model, T>(from context: Context<N>, at path: @autoclosure () -> (KeyPath<N._ModelState, T> & Sendable)) -> (() -> Void)? {
        let path = path()
        if let typedPath = path as? PartialKeyPath<M._ModelState> {
            paths.insert(typedPath)
        }
        return nil
    }
}
