import Foundation
import Dependencies
import OrderedCollections
import IssueReporting
import CustomDump
import Observation

@usableFromInline
final class Context<M: Model>: AnyContext, @unchecked Sendable {
    private let activations: [(M) -> Void]
    typealias ModifyCallback = (_ finished: Bool, _ force: Bool) -> (() -> Void)?
    /// Backing store for `modifyCallbacks` — the `onModify` callbacks registered on
    /// **synthetic** paths (environment / preference storage, memoize sentinels, the
    /// parents relationship). `nil` while none is registered. Only touched under `lock`;
    /// `@exclusivity(unchecked)` per the note at `AnyContext._modificationCount`.
    ///
    /// Callbacks on **tracked properties** live in `propertyModifyCallbacksStore`, keyed
    /// by the property's index, so a property write never hashes a key path to find them.
    @exclusivity(unchecked) private var modifyCallbacksStore: [PartialKeyPath<M._ModelState>: [Int: ModifyCallback]]?
    /// `modifyCallbacksStore != nil`, maintained by the `_modify` accessor below (the only
    /// mutation route). Read on every synthetic-path write: a plain `Bool` load, so the
    /// check needs neither the dictionary's generic metadata nor a `PartialKeyPath` hash.
    @exclusivity(unchecked) private var hasModifyCallbacks = false
    var modifyCallbacks: [PartialKeyPath<M._ModelState>: [Int: ModifyCallback]] {
        _read { yield modifyCallbacksStore ?? [:] }
        _modify {
            if modifyCallbacksStore != nil {
                yield &modifyCallbacksStore!
                if modifyCallbacksStore!.isEmpty { modifyCallbacksStore = nil }
            } else {
                var temp: [PartialKeyPath<M._ModelState>: [Int: ModifyCallback]] = [:]
                yield &temp
                if !temp.isEmpty { modifyCallbacksStore = temp }
            }
            // Only the two assignments above change the store's nil-ness, and both run after
            // the yield, so the flag can never disagree with the store — not even when the
            // caller's access is abandoned mid-yield (nothing after the yield runs then).
            hasModifyCallbacks = modifyCallbacksStore != nil
        }
    }
    /// The subscriptions in `modifyCallbacks` whose reader may need every change: an observer
    /// that doesn't merge changes, or a memoize (which does if one of its own readers does).
    /// Only touched under `lock`.
    private var everyChangeReaders: [PartialKeyPath<M._ModelState>: [Int: NeedsEveryChange]] = [:]

    /// Whether a reader of the synthetic `path` (a memoize's sentinel) needs every change to it.
    func hasReaderNeedingEveryChange(of path: @autoclosure () -> PartialKeyPath<M._ModelState>, visited: inout Set<MemoizeDependent.ID>) -> Bool {
        // Copied out: a reader may be on a context with another lock.
        let readers: [NeedsEveryChange] = lock {
            everyChangeReaders.isEmpty ? [] : everyChangeReaders[path()].map { Array($0.values) } ?? []
        }
        for reader in readers where reader(&visited) { return true }
        return false
    }

    /// `onModify` callbacks registered on tracked properties, keyed by the property's
    /// index (`_ModelStateType._trackedPropertyIndex(of:)`, resolved once at registration
    /// by `trackedIndex(of:)`). `nil` while none is registered — the common case for a
    /// property write, which consults `hasPropertyModifyCallbacks` first and hashes an
    /// `Int` only when there is something to find. Only touched under `lock`.
    @exclusivity(unchecked) private var propertyModifyCallbacksStore: [Int: [Int: ModifyCallback]]?
    /// `propertyModifyCallbacksStore != nil`, maintained by `propertyModifyCallbacks`'s
    /// `_modify` exactly as `hasModifyCallbacks` is by `modifyCallbacks`'s.
    @exclusivity(unchecked) private var hasPropertyModifyCallbacks = false
    var propertyModifyCallbacks: [Int: [Int: ModifyCallback]] {
        _read { yield propertyModifyCallbacksStore ?? [:] }
        _modify {
            if propertyModifyCallbacksStore != nil {
                yield &propertyModifyCallbacksStore!
                if propertyModifyCallbacksStore!.isEmpty { propertyModifyCallbacksStore = nil }
            } else {
                var temp: [Int: [Int: ModifyCallback]] = [:]
                yield &temp
                if !temp.isEmpty { propertyModifyCallbacksStore = temp }
            }
            hasPropertyModifyCallbacks = propertyModifyCallbacksStore != nil
        }
    }

    /// Per-context registrar identity tokens, one slot per tracked property
    /// (`M._ModelState._trackedPropertyCount`), created on first use. The table itself is
    /// allocated on the first token, not in `init`: a context that is never observed
    /// (children walked by a scan, short-lived hierarchies) pays nothing, and the eager
    /// allocation showed as +1–2 % on the activation benchmarks.
    ///
    /// **Guarded by `reference.lock`, not by the hierarchy `lock`.** A tracked read must
    /// register its access with the registrar BEFORE it projects the value under the
    /// hierarchy lock (see `trackedRead`), so it needs the token before that lock is taken
    /// — and it must not take the hierarchy lock twice, nor call the registrar inside it.
    /// The Reference's own lock is a leaf lock the read already takes to load `_context`;
    /// `Reference.liveContextAndObserverToken(_:)` resolves both in that one window. The
    /// write side (`finishWrite`) takes `reference.lock` for its fetch — after releasing
    /// the hierarchy lock on the direct path (the read side's order), inside it on the
    /// batched path (the established AnyContext.lock → Reference.lock order). Per tree,
    /// so no cross-tree contention: the old global cache's stripe lock was the same shape
    /// shared by every tree in the process.
    ///
    /// The `ObservationRegistrar` identifies what was accessed or changed by a key-path
    /// object, and with one registrar pair shared by the whole tree that object has to be
    /// unique per (context, property): `\_StateObserver<_State>[property:]`, with
    /// this context's address and the property's index packed into its one argument. Building
    /// that key path allocates (`_swift_getKeyPath` with arguments), so it is built once
    /// per slot and kept here. This table replaces a process-wide cache keyed by
    /// `(context, state key-path object)`: every tracked read and write in the process used
    /// to take one of its 16 stripe locks and retain/release its entry — two cache lines
    /// eight cores fight over — where a per-context slot is touched under the lock the
    /// access already holds and its refcount traffic stays on this context's line.
    ///
    /// Stored as `AnyObject?` to keep the `@available` off the stored property; every
    /// non-nil element is a `KeyPath<_StateObserver<M._ModelState>, AnyHashable>` (see
    /// `_observerTokenUnderReferenceLock(_:)`). `@exclusivity(unchecked)`: lock-protected,
    /// and never held open.
    @exclusivity(unchecked) private var _observerTokens: [AnyObject?] = []

    /// The registrar key paths of this context's synthetic observation paths: one per
    /// environment, preference or memoize key read here, plus the parents path. Like
    /// `_observerTokens` these are generic key paths with a subscript argument, which
    /// `_swift_getKeyPath` instantiates on every evaluation; the registrar needs one for
    /// each `access` even when nothing tracks, so an environment read at the leaf of a
    /// five-level tree built ten of them. Built once per (context, key) and kept.
    /// Guarded by `reference.lock` (see `Reference.syntheticObserverToken`).
    @exclusivity(unchecked) private var _syntheticObserverTokens: [_SyntheticObserverSlot: AnyObject] = [:]
    /// The parents path's entry of `_syntheticObserverTokens`, kept apart: one per context.
    @exclusivity(unchecked) private var _parentsObserverToken: AnyObject?

    /// `M._ModelState._trackedPropertyKeyPaths`, built on first use under `lock` and kept:
    /// index → key path for the paths that need a key-path object (a `TestAccess` or debug
    /// collector's `willAccess`/`didModify`, undo, exhaustivity messages) when the caller
    /// only has an index, and the reverse lookup for registrations that arrive with a key
    /// path (`onModify(for:)`, `excludeFromModifications`, `touch`). The static is computed
    /// — it rebuilds its array on every call — so it is called once per context, never per
    /// access.
    private var _trackedPathsStore: [PartialKeyPath<M._ModelState>]?
    /// Must be called with `lock` held.
    private var trackedPaths: [PartialKeyPath<M._ModelState>] {
        if let paths = _trackedPathsStore { return paths }
        let paths = M._ModelState._trackedPropertyKeyPaths
        _trackedPathsStore = paths
        return paths
    }

    /// The tracked-property indices this model type excludes from `observeModifications()` with
    /// `@ModelExcluded(.modifications)`; resolved on first use, then kept. See `ModelExclusions`.
    private var _typeModificationExcluded: Set<Int>?

    /// Whether a change to the tracked property at `index` is kept out of `observeModifications()`:
    /// marked `@ModelExcluded(.modifications)` on the model, or (deprecated) registered on this
    /// instance with `excludeFromModifications`.
    func isModificationExcluded(_ index: Int) -> Bool {
        if modificationExcludedIndices?.contains(index) == true { return true }
        return lock {
            if let excluded = _typeModificationExcluded { return excluded.contains(index) }
            let excluded = ModelExclusions.modificationExcludedIndices(of: self)
            _typeModificationExcluded = excluded
            return excluded.contains(index)
        }
    }

    /// The key path of the tracked property at `index`. Must be called with `lock` held.
    func trackedPath(_ index: Int) -> PartialKeyPath<M._ModelState> {
        trackedPaths[index]
    }

    /// The index of the tracked property `path` names, or `nil` for anything that is not a
    /// tracked property (synthetic subscripts, the identity path). Identity first — the
    /// macro's literal is usually the very same process-wide object as the caller's — then
    /// structural `==`, so an appended or generic-type key path (which the runtime does not
    /// intern) still resolves. A registration-time cost; never on the read/write path.
    /// Must be called with `lock` held.
    func trackedIndex(of path: AnyKeyPath) -> Int? {
        let paths = trackedPaths
        if let index = paths.firstIndex(where: { $0 === path }) { return index }
        return paths.firstIndex(where: { $0 == path })
    }

    /// The registrar identity token for the tracked property at `index`, created on first
    /// use, as the stored `AnyObject` (a `KeyPath<_StateObserver<M._ModelState>, AnyHashable>`;
    /// callers `unsafeDowncast` inside their own availability scope). Only reached when
    /// `useObservationRegistrar`, which is only ever true on OS versions that have the
    /// registrar. **Must be called with `reference.lock` held** — see `_observerTokens`;
    /// `Reference.liveContextAndObserverToken(_:)` / `Reference.observerToken(of:_:)` are
    /// the two callers and take it.
    func _observerTokenUnderReferenceLock(_ index: Int) -> AnyObject {
        if _observerTokens.isEmpty {
            _observerTokens = Array(repeating: nil, count: M._ModelState._trackedPropertyCount)
        } else if let token = _observerTokens[index] {
            return token
        }
        guard #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) else {
            preconditionFailure("SwiftModel: observer token requested without an ObservationRegistrar — this is a bug in SwiftModel.")
        }
        let token: KeyPath<_StateObserver<M._ModelState>, AnyHashable> =
            \_StateObserver<M._ModelState>[property: _ObserverPropertyKey(contextID: UInt(bitPattern: ObjectIdentifier(self)), propID: UInt(index))]
        _observerTokens[index] = token
        return token
    }
    /// The cached registrar key path for an environment key read on this context.
    @available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *)
    func environmentObserverToken(_ key: AnyHashableSendable) -> KeyPath<_StateObserver<M._ModelState>, AnyHashableSendable> {
        unsafeDowncast(reference.syntheticObserverToken(of: self, .init(kind: .environment, key: key)) { [modelID = reference.modelID] in
            \_StateObserver<M._ModelState>[environmentKey: _ObserverStorageKey(key: key, modelID: modelID)]
        }, to: KeyPath<_StateObserver<M._ModelState>, AnyHashableSendable>.self)
    }

    /// The cached registrar key path for a preference key read on this context.
    @available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *)
    func preferenceObserverToken(_ key: AnyHashableSendable) -> KeyPath<_StateObserver<M._ModelState>, AnyHashableSendable> {
        unsafeDowncast(reference.syntheticObserverToken(of: self, .init(kind: .preference, key: key)) { [modelID = reference.modelID] in
            \_StateObserver<M._ModelState>[preferenceKey: _ObserverStorageKey(key: key, modelID: modelID)]
        }, to: KeyPath<_StateObserver<M._ModelState>, AnyHashableSendable>.self)
    }

    /// The cached registrar key path for a memoize key on this context.
    @available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *)
    func memoizeObserverToken(_ key: AnyHashableSendable) -> KeyPath<_StateObserver<M._ModelState>, AnyHashableSendable> {
        unsafeDowncast(reference.syntheticObserverToken(of: self, .init(kind: .memoize, key: key)) { [modelID = reference.modelID] in
            \_StateObserver<M._ModelState>[memoizeKey: _ObserverStorageKey(key: key, modelID: modelID)]
        }, to: KeyPath<_StateObserver<M._ModelState>, AnyHashableSendable>.self)
    }

    /// The cached registrar key path for this context's parents relationship.
    @available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *)
    var parentsObserverToken: KeyPath<_StateObserver<M._ModelState>, [ModelID]> {
        unsafeDowncast(reference.syntheticObserverToken(of: self, nil) { [modelID = reference.modelID] in
            \_StateObserver<M._ModelState>[parentsOf: modelID]
        }, to: KeyPath<_StateObserver<M._ModelState>, [ModelID]>.self)
    }

    /// `_syntheticObserverTokens[slot]` (`_parentsObserverToken` for a nil slot), built with
    /// `make` on first use. **Must be called with `reference.lock` held.**
    func _syntheticObserverTokenUnderReferenceLock(_ slot: _SyntheticObserverSlot?, make: () -> AnyObject) -> AnyObject {
        guard let slot else {
            if let token = _parentsObserverToken { return token }
            let token = make()
            _parentsObserverToken = token
            return token
        }
        if let token = _syntheticObserverTokens[slot] { return token }
        let token = make()
        _syntheticObserverTokens[slot] = token
        return token
    }

    @usableFromInline let reference: Reference
    /// The generation of `reference` at the time this context called `setContext`.
    /// Used by `deinit` to avoid niling `_stateHolder` when a newer context has
    /// re-anchored the same Reference (e.g. a `static let testValue` model reused
    /// across tests).
    private var referenceGeneration: Int = 0

    // Seed model with correct `let` property values (e.g. LockedValue counters).
    // Set to localModel after withContextAdded so that var properties are backed by
    // _stateHolder (live source). context.model switches this to .reference source
    // so that reading tracked properties triggers trackedRead → observation.
    // Only written once during init; thereafter read-only (under lock for thread safety).
    var _modelSeed: M

    /// - Parameter baseDependencies: Under `ModelOption.singleOwnership`, the dependencies an
    ///   injected dependency model starts from: its host's plus the `withDependencies` layers
    ///   of its injector up to and including the one that injected it. Nil: the parent's.
    init(model: M, lock: NSRecursiveLock, dependencies: ((inout ModelDependencies) -> Void)?, parent: AnyContext?, isDepContext: Bool = false, baseDependencies: DependencyValues? = nil) {
        // Allow `.initial` (normal first-time anchoring) and `.destructed` (re-anchoring a static
        // dependency model across test runs, or re-anchoring via undo). Block `.active` (already has
        // a live context) and `.frozenCopy` snapshots which must not be anchored.
        if model.context != nil || model.lifetime == .frozenCopy {
            reportModelUseIssue("It is not allowed to add an already anchored or frozen \(modelTypeName(M.self)) model, instead create a new instance.", .write)
        }
        // initialCopy transitions the source to .live without creating a new Reference.
        // All pre-anchor copies of this model share the same Reference (class). After
        // setContext is called below, those copies automatically route to this context
        // via ref._context — no _linkedReference forwarding needed.
        var localModel = model.initialCopy

        let modelSetup = model.modelSetup
        let setupClosures = modelSetup?.setupClosures ?? []
        self.activations = modelSetup?.activations ?? []
        // The Reference is the one already in the model (shared by all pre-anchor copies).
        // `initialCopy` may transform `.reference` → `.pending` (for undo restore captures), so
        // use `_anyReference` to cover all source kinds rather than `_liveReference` alone.
        reference = localModel.modelContext._source._anyReference
        _modelSeed = localModel  // Phase-1 placeholder; updated in phase 2 after withContextAdded.
        super.init(lock: lock, parent: parent, isDepContext: isDepContext)
        referenceIdentity = ObjectIdentifier(reference)

        var dependencyModels: [AnyHashableSendable: ModelDependencies.DepModelEntry] = [:]
        let modelSetupDeps = modelSetup?.dependencies ?? []
        let hasOverrides = dependencies != nil || !modelSetupDeps.isEmpty
        hasOwnDependencyOverrides = hasOverrides
        if isDepContext, enforcesSingleOwnership {
            injectedDependencyLayers = (dependencies.map { [$0] } ?? []) + modelSetupDeps
        }

        // Under single ownership each `withDependencies` closure is a layer: a dependency model
        // injected in a layer is configured by the dependencies as they stand after that layer.
        var layerDependencies: [AnyHashableSendable: DependencyValues] = [:]
        var layerOverrides: [AnyHashableSendable: [AnyHashableSendable: String]] = [:]
        let recordsLayers = enforcesSingleOwnership
        func recordLayer(_ contextDependencies: ModelDependencies) {
            guard recordsLayers else { return }
            for key in contextDependencies.models.keys where layerDependencies[key] == nil {
                layerDependencies[key] = contextDependencies.dependencies
                layerOverrides[key] = contextDependencies.overriddenKeys
            }
        }
        var ownOverrides: [AnyHashableSendable: String] = [:]

        if hasOverrides || parent == nil {
            // Full ceremony: root context, or context with explicit dependency overrides.
            // For child contexts, install parent.capturedDependencies (which includes all parent
            // dep overrides) as _current before applying this context's own overrides. This ensures
            // child contexts inherit the parent's explicit dep overrides, not just the Phase-1
            // initial values that withDependencies(from: parent) would provide.
            // For root contexts (parent == nil), self.capturedDependencies == .init() here, so
            // withOwnDependencies is a no-op and withDependencies starts from the default values.
            func applyLayers() {
                Dependencies.withDependencies {
                    var contextDependencies = ModelDependencies(dependencies: $0)
                    if let dependencies {
                        dependencies(&contextDependencies)
                        recordLayer(contextDependencies)
                    }
                    for dependency in modelSetupDeps {
                        dependency(&contextDependencies)
                        recordLayer(contextDependencies)
                    }

                    $0 = contextDependencies.dependencies
                    dependencyModels = contextDependencies.models
                    if recordsLayers {
                        ownOverrides = contextDependencies.overriddenKeys
                    }
                } operation: {
                    capturedDependencies = DependencyValues._current
                }
            }
            if let baseDependencies {
                DependencyValues.$_current.withValue(baseDependencies) { applyLayers() }
            } else {
                (parent ?? self).withOwnDependencies { applyLayers() }
            }
        } else {
            // Fast-path: child inherits parent dependencies unchanged. DependencyValues uses
            // COW internally (shared storage + shared CachedValues class), so this is O(1).
            capturedDependencies = baseDependencies ?? parent!.capturedDependencies
        }

        // If this Reference was previously destroyed (re-anchoring a static let testValue),
        // restore state from _genesisState so withContextAdded can traverse children.
        // The full re-anchoring reset (_isDestructed, generation) happens in setContext below.
        if !ownOverrides.isEmpty {
            ownDependencyOverrides = ownOverrides
        }

        reference.prepareForReanchoring()

        // Create pre-`withContextAdded` snapshots for RMW pollution protection.
        // A stored child's dep closure may perform a read-modify-write on an inherited dep
        // (e.g. deps.envProp.state = "childDefault"). Because @_ModelTracked generates
        // nonmutating _modify, the RMW mutates the shared Reference's class state in place
        // without going through ModelDependencies.subscript — so dependencyModels[key].model
        // still points to the same Reference, but its state and _stateVersion have changed.
        // DepModelEntry.capturedVersion records _stateVersion at write time. After
        // withContextAdded, if _stateVersion changed the dep model in dependencyModels is
        // polluted; we use the pre-snapshot clone (correct state, fresh modelID, no cache
        // collision) instead. If version unchanged, we use entry.model directly — this is
        // critical for sharing: sibling children with the same dep model instance share one
        // dep context via _PendingDepKey (same modelID → cache hit).
        var depPreSnapshots: [AnyHashableSendable: any Model] = [:]
        if !dependencyModels.isEmpty {
            func makeClone<D: Model>(_ m: D) -> any Model { m.initialDependencyCopy }
            for (key, entry) in dependencyModels {
                depPreSnapshots[key] = makeClone(entry.model)
            }
        }

        localModel.withContextAdded(context: self)
        // Nil out access on localModel: the incoming model may carry ModelSetupAccess
        // (or another access) in _access. Storing it would create a retain cycle:
        //   Context → localModel → _access → ModelSetupAccess → anchor → Context
        localModel.modelContext.access = nil
        // Store the final seed: correct `let` values + live source (.live → .reference on read).
        _modelSeed = localModel
        assert(reference.hasState || M._ModelState.self == _EmptyModelState.self,
               "Context<\(M.self)>.init: Reference has no state after withContextAdded")
        referenceGeneration = reference.setContext(self)
        // Before activation, so a child's first read of a computed environment key (in its
        // own onActivate at the earliest) already finds this model's providers.
        installProviders()

        // Capture localModel (has correct `let` values) for use during onActivate().
        // Transition to .reference source so node._context is non-nil inside onActivate().
        // Access is set at call time (mirrors the original `model` computed property).
        // Cleared after first call so the model doesn't outlive activation.
        let capturedSetups = setupClosures
        let capturedActivations = activations
        let capturedReference = reference
        pendingActivation = { [localModel, capturedSetups, capturedActivations, capturedReference] in
            var m = localModel
            m.modelContext.setReference(capturedReference)
            m.modelContext.access = ModelAccess.stampable
            for setup in capturedSetups {
                setup(m)
            }
            AnyCancellable.$contexts.withValue(AnyCancellable.contexts + [CancellableKey(key: ContextCancellationKey.onActivate)]) {
                m.onActivate()
            }
            for activation in capturedActivations {
                activation(m)
            }
        }

        // Use withOwnDependencies so that setupModelDependency's Context<D>.init sees
        // self.capturedDependencies as _current, not the caller's task-local. Without this,
        // a background task from an ancestor context would contaminate the model-dep context
        // with the ancestor's DependencyValues via the withDependencies(from: parent) merge.
        if !dependencyModels.isEmpty {
            withOwnDependencies {
                withPostActions { postActions in
                    for (key, entry) in dependencyModels {
                        // If a stored child's RMW mutated this dep's Reference (bypassing
                        // ModelDependencies.subscript), _stateVersion will have changed. In
                        // that case use the pre-snapshot clone — correct state, fresh modelID,
                        // avoids _PendingDepKey cache collision with the child's dep context.
                        // If version unchanged, use entry.model directly so its modelID is
                        // preserved for sharing (sibling children with the same dep instance
                        // share one dep context via _PendingDepKey cache hit).
                        func currentVer<D: Model>(_ m: D) -> Int { m.modelContext._source.reference._stateVersion }
                        let versionChanged = currentVer(entry.model) != entry.capturedVersion
                        var model: any Model = versionChanged ? depPreSnapshots[key]! : entry.model
                        // For dep contexts: if an ancestor already has an explicit dep context for
                        // this type (set by the ancestor's dep loop which ran before ours), skip
                        // creating a competing local one. nearestDependencyContext will find it.
                        if isDepContext,
                           nearestDependencyContext(for: ObjectIdentifier(type(of: model))) != nil {
                            continue
                        }
                        setupModelDependency(&model, cacheKey: nil, layer: layerDependencies[key], layerOverrides: layerOverrides[key] ?? ownDependencyOverrides, postSetups: &postActions)
                        if versionChanged {
                            // capturedDependencies still has the RMW-polluted original Reference;
                            // update it to point to the clone's live Reference.
                            entry.restoreInto(&capturedDependencies, model)
                        }
                        if !isDepContext {
                            setCachedDependencyValue(model, for: key)
                        }
                    }
                }
            }
        }
    }

    deinit {
        // Nil _stateHolder to break potential retain cycles: closures in _State
        // can capture .reference models that hold this Reference, which holds
        // _stateHolder strongly. The generation guard prevents niling state that
        // a newer Context already claimed (re-anchored static dependency models).
        reference.clearStateForGeneration(referenceGeneration)
    }

    override func setRegisteredPosition(_ position: Int) {
        reference.setRegisteredPosition(position)
    }

    /// Under single ownership, an injected dependency model's own `withDependencies` layers,
    /// reapplied when it is settled where its injectors meet. Set once in `init`.
    private var injectedDependencyLayers: [(inout ModelDependencies) -> Void] = []

    override func reconfigureInjectedDependency(from base: DependencyValues) {
        let layers = injectedDependencyLayers
        guard !layers.isEmpty else {
            capturedDependencies = base
            return
        }
        DependencyValues.$_current.withValue(base) {
            Dependencies.withDependencies {
                var contextDependencies = ModelDependencies(dependencies: $0)
                for layer in layers {
                    layer(&contextDependencies)
                }
                $0 = contextDependencies.dependencies
            } operation: {
                capturedDependencies = DependencyValues._current
            }
        }
    }

    override func onActivate() -> Bool {
        let shouldActivate = super.onActivate()

        // Under single ownership, settle the dependency models this model injected before
        // anything in it activates: every injection of the same change is recorded by now.
        if shouldActivate {
            let injected = lock { () -> [AnyContext] in
                let pending = pendingInjectedDependencies
                pendingInjectedDependencies = []
                return pending
            }
            for dependency in injected {
                dependency.settleInjectedDependency()
            }
        }

        // `pendingActivation` must be consumed exactly once, by the single caller that won the
        // atomic anchored→active transition in `super.onActivate()` (which returns `true` only
        // for the first activation). Read-and-nil it under the hierarchy lock: concurrent
        // `onActivate()` calls on the same context — e.g. two concurrent collection writers each
        // running the `structuralChange` re-activation loop in `_performCollectionSet`, which
        // runs OUTSIDE `stateTransaction` — would otherwise race on this `var` (one writing `nil`
        // while another reads/calls it). Losers (`shouldActivate == false`) never touch it.
        if shouldActivate {
            let pending = lock { () -> (() -> Void)? in
                let p = pendingActivation
                pendingActivation = nil
                return p
            }
            if let pending {
                ExhaustivityAudit.activating(typeDescription, pending)
            }
        }

        for child in lock(allChildren) {
            _ = child.onActivate()
        }

        return shouldActivate
    }

    override func onRemoval(callbacks: inout [() -> Void]) {
        super.onRemoval(callbacks: &callbacks)
        // Must acquire own lock explicitly. When a separately-anchored model is added as a
        // child of another hierarchy, teardown runs under the PARENT's lock, which differs
        // from self.lock. The memoize GCD callback acquires self.lock and reads modifyCallbacks
        // concurrently — without this, the two threads race on modifyCallbacksStore.
        // NSRecursiveLock makes this safe for the same-hierarchy case (re-entrant).
        let modifies = lock {
            let m = modifyCallbacks.values.flatMap({ $0.values }) + propertyModifyCallbacks.values.flatMap({ $0.values })
            modifyCallbacks.removeAll()
            propertyModifyCallbacks.removeAll()
            everyChangeReaders.removeAll()
            return m
        }

        callbacks.append {
            for cont in modifies {
                cont(true, false)?()
            }
        }

        reference.destruct(lastParent: lastParent, lastDependencies: capturedDependencies, isDependency: isDepContext)

        // The removed model reads its last state until this release resets it to the
        // initial one, which breaks retain cycles through closures it stored. The release
        // swaps the state holding this tree's lock (lock order: hierarchy lock → Reference
        // lock, as in `destruct()` above, so a concurrent `Context.subscript._read` can't
        // race on `reference.state`), and lets go of the old state after both locks drop,
        // so deinits it triggers can re-enter them. Generation-guarded: a re-anchor before
        // the release must not have its live state wiped (see `clear(ifGeneration:)`).
        // It holds the Reference weakly (a removed model nothing holds has no cycle to
        // break) and never this context.
        let contextLock = self.lock
        let generation = referenceGeneration
        let release: @Sendable (_ removedAt: UInt64?) -> Void = { [weak reference] removedAt in
            guard let reference else { return }
            contextLock.lock()
            let stateToRelease = reference.clear(ifGeneration: generation, removedAt: removedAt)
            contextLock.unlock()
            _fixLifetime(stateToRelease)
        }

        guard isTesting else {
            // Outside tests the last state stays readable for `lastSeenTimeToLive`. A read
            // after that is reported, with the time since this removal.
            let removedAt = LastSeenReleaseQueue.monotonicNanoseconds()
            LastSeenReleaseQueue.shared.schedule { release(removedAt) }
            return
        }

        // Under a test scope the release waits for the scope's end instead (see
        // `ModelAccess.deferLastSeenRelease`): until then the removed model reads its
        // last state, as it does during production's time to live. The scope belongs to
        // the tree's root, reached through the ancestor that survived this removal (or
        // this context, when it is the root). Dependency models, and removals outside a
        // test scope, release once the callbacks have run (so `onCancel` closures can still
        // read model state): a `static let testValue` is shared by every test, and the next
        // one must not read this one's last state while setting up its dependencies.
        let scopeAccess = isDepContext ? nil : (lastParent?.parent ?? self).rootParent.modelAccess
        let releaseNow: @Sendable () -> Void = { release(nil) }
        if scopeAccess?.deferLastSeenRelease(releaseNow) != true {
            callbacks.append(releaseNow)
        }
    }

    func sendEvent(_ event: Any, model: any Model, to relation: ModelRelation, context: AnyContext) {
        let eventInfo = EventInfo(event: event, model: model, context: context)
        sendEvent(eventInfo, to: relation)
    }

    // MARK: - Parents observation

    // The key path used to represent the parents relationship in the observation system.
    // Using a subscript on _ModelState guarantees no collision with user-defined properties on M.
    private var parentsObservationPath: KeyPath<M._ModelState, [ModelID]>&Sendable { \M._ModelState[_parentsObservationKey: _ParentsObservationKey()] }

    // A _ModelContext wrapping this context, used to delegate to the shared
    // willAccess/didModify helpers which handle all observation paths uniformly.
    private var modelContext: _ModelContext<M> { _ModelContext(context: self) }

    override func willAccessParents() {
        // Every key path below is an autoclosure argument: they are generic key paths with
        // subscript arguments (`_swift_getKeyPath`), expensive to build, and each consumer
        // bails out before using it when nothing observes.
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            willAccessSyntheticPath(parentsObserverToken)
        }
        modelContext.willAccess(at: parentsObservationPath)?()
    }

    override func willModifyParents() {
        // willSet is called as part of the didModify closure returned by _ModelContext.didModify.
        // Nothing needed here — the modify closure captures willSet/didSet together.
    }

    override func didModifyParents(callbacks: inout [() -> Void]) {
        let path = parentsObservationPath
        didModify()
        let mc = modelContext
        let modifyCallbacksForPath = modifyCallbacks[path]?.values.compactMap { $0(false, false) } ?? []
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            invokeDidModifySyntheticPath(parentsObserverToken)
        }
        callbacks.append {
            mc.invokeDidModify(at: path)?()
            for c in modifyCallbacksForPath { c() }
        }
        var didModifyCallbacks: [() -> Void] = []
        didModify(callbacks: &didModifyCallbacks, kind: .parentRelationship, depth: 0, origin: self)
        callbacks.append(contentsOf: didModifyCallbacks)
    }

    override func willAccessStorage<V>(_ storage: ContextStorage<V>) {
        // Skip all observation when applying Access closures to snapshot copies inside the
        // isEqualIncludingIds lock. Keypath creation via _swift_getKeyPath can deadlock
        // when the Swift runtime lock is held on another thread.
        guard !threadLocals.isApplyingSnapshot else { return }

        // Untyped path — drives Observed {} / SwiftUI / AccessCollector observation.
        // Registrar call uses _StateObserver (no Model Observable conformance needed).
        // The key paths are autoclosures: nothing is instantiated unless an observer is active.
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            willAccessSyntheticPath(environmentObserverToken(storage.key))
        }
        modelContext.willAccess(at: \M._ModelState[environmentKey: storage.key] as KeyPath<M._ModelState, AnyHashableSendable>&Sendable)?()

        // Typed writable path on M._ModelState — drives TestAccess snapshot tracking so that
        // `model.node.local.myKey`/`model.node.environment.myKey` inside expect {} is fully assertable.
        // \M._ModelState[_metadata: storage.key] is a WritableKeyPath<_, V> indexed by the storage's
        // key alone, so distinct storages produce distinct paths. The index must not be the
        // `ContextStorage<V>` itself — see `_ModelStateType[_metadata:]`.
        // Tag the access as `.metadata` so TestAccess records it under the correct exhaustivity area.
        //
        // The getter on _ModelStateType._metadata stubs have fatalError — TestAccess reads the value
        // via the precomputedStorageValue thread-local instead of calling the getter.
        // The re-entry guard (isAccessingMetadataStorage) is no longer needed since calling the getter
        // is no longer possible from TestAccess, but we keep it for clarity of intent.
        guard !threadLocals.isAccessingMetadataStorage else { return }
        // No active access: nothing consumes the typed path or the pre-computed value.
        let mc = metadataModelContext()
        guard let activeAccess = mc.activeAccess else {
            // A test reading storage outside a predicate: only the racy-read diagnostics
            // look. `isTesting` keeps production off this path.
            if isTesting, let fallback = fallbackTestAccess {
                threadLocals.withValue(storage.name, at: \.storageName) {
                    let typedPath: WritableKeyPath<M._ModelState, V> = \M._ModelState[_metadata: storage.key]
                    fallback.willAccessWithoutHandleAccess(from: self, at: typedPath)
                }
            }
            return
        }
        let typedPath: WritableKeyPath<M._ModelState, V>&Sendable = \M._ModelState[_metadata: storage.key]
        let storageArea: _ExhaustivityBits = storage.propagation == .environment ? .environment : .local
        // Pre-compute storage value so any code that needs to read it (TestAccess's
        // `didModify`, the debug initial-value capture in `ViewAccess.willAccess`) can
        // do so without invoking the `_ModelStateType[_metadata:]` `fatalError()`
        // stub getter. The same value is exposed both during the `willAccess` call
        // and around the returned closure — symmetric with `didModifyStorage`'s
        // behaviour, and the only way for `willAccess` to capture an `old` value for
        // `.withValue` / `.withDiff` debug emissions on these synthetic paths.
        let storageValue: V = lock { (contextStorage[storage.key]?.value as? V) ?? storage.defaultValue }
        let closureOpt = threadLocals.withValue(storageArea, at: \.modificationArea) {
            threadLocals.withValue(storage.name, at: \.storageName) {
                threadLocals.withValue(storageValue as Any, at: \.precomputedStorageValue) {
                    activeAccess.willAccess(from: self, at: typedPath)
                }
            }
        }
        if let closure = closureOpt {
            threadLocals.withValue(true, at: \.isAccessingMetadataStorage) {
                threadLocals.withValue(storageValue as Any, at: \.precomputedStorageValue) {
                    closure()
                }
            }
        }
    }

    override func didModifyStorage<V>(_ storage: ContextStorage<V>) {
        // Batch all ObservationRegistrar willSet/didSet notifications so that the two
        // invokeDidModify calls below (untyped + typed paths) fire only one drain at the end
        // instead of one per call.
        _withBatchedUpdates {
            // Untyped path — drives Observed {} / SwiftUI / AccessCollector observation.
            // Registrar call uses _StateObserver (no Model Observable conformance needed).
            let untypedPath: KeyPath<M._ModelState, AnyHashableSendable>&Sendable = \M._ModelState[environmentKey: storage.key]
            // Typed writable path on M._ModelState — drives TestAccess didModify so writes are tracked.
            // Tag the modification as `.metadata` so TestAccess records it under the correct area.
            let typedPath: WritableKeyPath<M._ModelState, V>&Sendable = \M._ModelState[_metadata: storage.key]
            let mc = metadataModelContext()

            lock { self.didModify() }
            if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
                invokeDidModifySyntheticPath(environmentObserverToken(storage.key))
            }
            modelContext.invokeDidModify(at: untypedPath)?()
            // Pre-compute new value for both TestAccess.didModify and DebugAccessCollector
            // post-lock callbacks (the _metadata stub getter calls fatalError()).
            let newValue: V = lock { (contextStorage[storage.key]?.value as? V) ?? storage.defaultValue }
            if !threadLocals.isAccessingMetadataStorage {
                let storageArea: _ExhaustivityBits = storage.propagation == .environment ? .environment : .local
                threadLocals.withValue(true, at: \.isAccessingMetadataStorage) {
                    threadLocals.withValue(storageArea, at: \.modificationArea) {
                        threadLocals.withValue(storage.name, at: \.storageName) {
                            threadLocals.withValue(StorageExclusion(key: storage.key, excluded: storage.excluded), at: \.storageExclusion) {
                                threadLocals.withValue(newValue as Any, at: \.precomputedStorageValue) {
                                    if let activeAccess = mc.activeAccess {
                                        _ = activeAccess.didModify(from: self, at: typedPath)?()
                                    } else if isTesting {
                                        // Only the racy-read diagnostics look at it.
                                        fallbackTestAccess?.didModifyWithoutHandleAccess(from: self, at: typedPath)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            // Use the typed path for post-lock callbacks so modifyCallbacks keyed on it fire correctly.
            // Set precomputedStorageValue while building (not just running) post-lock callbacks:
            // DebugAccessCollector's onModify callback runs during buildPostLockCallbacks
            // (inside the context lock) and reads precomputedStorageValue to get the new value
            // without calling the fatalError() getter stub.
            #if DEBUG
            let storagePropArea = storage.propagation == .environment ? "environment" : "local"
            let storagePropName = storage.name
            let envPropDesc: (@Sendable () -> String?)? = { "\(storagePropArea).\(storagePropName)" }
            let postLockCallbacks = threadLocals.withValue(newValue as Any, at: \.precomputedStorageValue) {
                lock { buildPostLockCallbacks(for: typedPath, kind: .environment, propertyDescription: envPropDesc, skipModification: storage.excluded.contains(.modifications)) }
            }
            #else
            let postLockCallbacks = threadLocals.withValue(newValue as Any, at: \.precomputedStorageValue) {
                lock { buildPostLockCallbacks(for: typedPath, kind: .environment, skipModification: storage.excluded.contains(.modifications)) }
            }
            #endif
            // The post-lock callbacks themselves need the same context-storage thread-locals
            // in scope: `ViewAccess.onModify`-registered closures (DEBUG) fire here and
            // dispatch `emitDebugTrigger`, whose `readValue()` reads
            // `precomputedStorageValue` and whose `debugPropertyName` reads
            // `storageName` / `modificationArea` — the `_metadata[…]` getter stub
            // `fatalError`s otherwise.
            let runArea: _ExhaustivityBits = storage.propagation == .environment ? .environment : .local
            threadLocals.withValue(runArea, at: \.modificationArea) {
                threadLocals.withValue(storage.name, at: \.storageName) {
                    threadLocals.withValue(newValue as Any, at: \.precomputedStorageValue) {
                        runPostLockCallbacks(postLockCallbacks)
                    }
                }
            }
        }
    }

    override func willAccessPreference<V>(_ storage: PreferenceStorage<V>) {
        // Skip all observation when applying Access closures to snapshot copies inside the
        // isEqualIncludingIds lock. Keypath creation via _swift_getKeyPath can deadlock
        // when the Swift runtime lock is held on another thread.
        guard !threadLocals.isApplyingSnapshot else { return }

        // Untyped path — drives Observed {} / SwiftUI / AccessCollector observation.
        // Registrar call uses _StateObserver (no Model Observable conformance needed).
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            willAccessSyntheticPath(preferenceObserverToken(storage.key))
        }
        modelContext.willAccess(at: \M._ModelState[preferenceKey: storage.key] as KeyPath<M._ModelState, AnyHashableSendable>&Sendable)?()

        // The typed writable path for TestAccess is now handled by willAccessPreferenceValue,
        // called after preferenceValue finishes aggregating with the computed value in hand.
        // Registering it here (during reduceHierarchy traversal) would require reading back
        // the value via model.context![path], which re-enters preferenceValue under a lock
        // and can deadlock due to lock-ordering inversion with background tasks.
    }

    override func willAccessPreferenceValue<V>(_ storage: PreferenceStorage<V>, value: V) {
        // Skip all observation when applying Access closures to snapshot copies inside the
        // isEqualIncludingIds lock (same guard as willAccessPreference).
        guard !threadLocals.isApplyingSnapshot else { return }

        // Typed writable path on M._ModelState — drives TestAccess snapshot tracking.
        // Called after preferenceValue has finished aggregating, with the computed value
        // already in hand. This avoids re-entering preferenceValue (which acquires child
        // locks) while the caller's context lock may still be held.
        guard !threadLocals.isAccessingMetadataStorage else { return }
        let mc = metadataModelContext()
        guard let activeAccess = mc.activeAccess else { return }
        let typedPath: WritableKeyPath<M._ModelState, V>&Sendable = \M._ModelState[_preference: storage.key]
        // Set `precomputedPreferenceValue` both during the `willAccess` call and around
        // its returned closure — symmetric with the `precomputedStorageValue` pattern in
        // `willAccessStorage`. Required so any callee that needs the aggregated value
        // (the debug initial-value capture in `ViewAccess.willAccess` for the typed
        // `[_preference:]` path) can read it without invoking the `fatalError()` stub
        // getter.
        let closureOpt = threadLocals.withValue(.preference, at: \.modificationArea) {
            threadLocals.withValue(storage.name, at: \.storageName) {
                threadLocals.withValue(value as Any, at: \.precomputedPreferenceValue) {
                    activeAccess.willAccess(from: self, at: typedPath)
                }
            }
        }
        if let closure = closureOpt {
            // Store the pre-computed aggregated value so the TestAccess willAccess closure
            // can use it instead of re-reading via context[path] (which would
            // re-enter preferenceValue under a lock and deadlock).
            threadLocals.withValue(true, at: \.isAccessingMetadataStorage) {
                threadLocals.withValue(value as Any, at: \.precomputedPreferenceValue) {
                    closure()
                }
            }
        }
    }

    override func didModifyPreference<V>(_ storage: PreferenceStorage<V>) {
        // Batch all registrar notifications across this context's two invokeDidModify calls
        // AND the entire parent-chain walk (notifyPreferenceChange), so there is one drain
        // at the end rather than one per context level.
        _withBatchedUpdates {
            // Untyped path — drives Observed {} / SwiftUI / AccessCollector observation.
            // Registrar call uses _StateObserver (no Model Observable conformance needed).
            let untypedPath: KeyPath<M._ModelState, AnyHashableSendable>&Sendable = \M._ModelState[preferenceKey: storage.key]
            // Typed writable path on M._ModelState — drives TestAccess didModify so writes are tracked.
            let typedPath: WritableKeyPath<M._ModelState, V>&Sendable = \M._ModelState[_preference: storage.key]
            let mc = metadataModelContext()

            lock { self.didModify() }
            if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
                invokeDidModifySyntheticPath(preferenceObserverToken(storage.key))
            }
            modelContext.invokeDidModify(at: untypedPath)?()
            // Pre-compute new value for both TestAccess.didModify and DebugAccessCollector
            // post-lock callbacks (the _preference stub getter calls fatalError()).
            let newValue: V = lock { preferenceStorage[storage.key]?.value as? V ?? storage.defaultValue }
            if !threadLocals.isAccessingMetadataStorage {
                threadLocals.withValue(true, at: \.isAccessingMetadataStorage) {
                    threadLocals.withValue(.preference, at: \.modificationArea) {
                        threadLocals.withValue(storage.name, at: \.storageName) {
                            threadLocals.withValue(StorageExclusion(key: storage.key, excluded: storage.excluded), at: \.storageExclusion) {
                                threadLocals.withValue(newValue as Any, at: \.precomputedPreferenceValue) {
                                    mc.activeAccess?.didModify(from: self, at: typedPath)?()
                                }
                            }
                        }
                    }
                }
            }
            // Post-lock callbacks for this context.
            // Set precomputedPreferenceValue while building (not just running) post-lock callbacks:
            // DebugAccessCollector's onModify callback runs during buildPostLockCallbacks
            // (inside the context lock) and reads precomputedPreferenceValue to get the new value
            // without calling the fatalError() getter stub.
            #if DEBUG
            let prefName = storage.name
            let prefPropDesc: (@Sendable () -> String?)? = { "preference.\(prefName)" }
            let postLockCallbacks = threadLocals.withValue(newValue as Any, at: \.precomputedPreferenceValue) {
                lock { buildPostLockCallbacks(for: typedPath, kind: .preferences, propertyDescription: prefPropDesc, skipModification: storage.excluded.contains(.modifications)) }
            }
            #else
            let postLockCallbacks = threadLocals.withValue(newValue as Any, at: \.precomputedPreferenceValue) {
                lock { buildPostLockCallbacks(for: typedPath, kind: .preferences, skipModification: storage.excluded.contains(.modifications)) }
            }
            #endif
            // The post-lock callbacks themselves need the same preference thread-locals
            // in scope: `ViewAccess.onModify`-registered closures (DEBUG) fire here and
            // dispatch `emitDebugTrigger`, whose `readValue()` reads
            // `precomputedPreferenceValue` and whose `debugPropertyName` reads
            // `storageName` / `modificationArea` — the `_preference[…]` getter stub
            // `fatalError`s otherwise.
            threadLocals.withValue(.preference, at: \.modificationArea) {
                threadLocals.withValue(storage.name, at: \.storageName) {
                    threadLocals.withValue(newValue as Any, at: \.precomputedPreferenceValue) {
                        runPostLockCallbacks(postLockCallbacks)
                    }
                }
            }

            // Preferences are bottom-up: a child contribution change must invalidate ancestor observers.
            // Use notifyPreferenceChange (not didModifyPreference) so that only the untyped observation
            // path fires on ancestors — this prevents TestAccess from recording spurious ValueUpdate
            // entries for ancestor nodes that never wrote their own preference contribution.
            let parents = lock(self.parents)
            for parent in parents {
                parent.notifyPreferenceChange(storage)
            }
        }
    }

    /// Fires only the untyped observation path upward through the hierarchy.
    ///
    /// Used by upward preference propagation to invalidate ancestor observers (Observed {}, SwiftUI)
    /// without creating TestAccess ValueUpdate entries. The typed `_preference` path is intentionally
    /// omitted — ancestors that never wrote a contribution should not appear in exhaustion reports.
    override func notifyPreferenceChange<V>(_ storage: PreferenceStorage<V>) {
        let untypedPath: KeyPath<M._ModelState, AnyHashableSendable>&Sendable = \M._ModelState[preferenceKey: storage.key]
        lock { self.didModify() }
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            invokeDidModifySyntheticPath(preferenceObserverToken(storage.key))
        }
        modelContext.invokeDidModify(at: untypedPath)?()
        let typedPath: WritableKeyPath<M._ModelState, V>&Sendable = \M._ModelState[_preference: storage.key]
        #if DEBUG
        let prefName = storage.name
        let prefPropDesc: (@Sendable () -> String?)? = { "preference.\(prefName)" }
        let postLockCallbacks = lock { buildPostLockCallbacks(for: typedPath, kind: .preferences, propertyDescription: prefPropDesc, skipModification: storage.excluded.contains(.modifications)) }
        #else
        let postLockCallbacks = lock { buildPostLockCallbacks(for: typedPath, kind: .preferences, skipModification: storage.excluded.contains(.modifications)) }
        #endif
        runPostLockCallbacks(postLockCallbacks)

        let parents = lock(self.parents)
        for parent in parents {
            parent.notifyPreferenceChange(storage)
        }
    }

    /// Returns a _ModelContext for use in context storage willAccess/didModify notifications.
    ///
    /// Access is derived from task-locals (`ModelAccess.active` or `ModelAccess.current`),
    /// which are set by callers that need TestAccess tracking (predicate evaluation,
    /// task execution, and direct model method calls via LocalValues/EnvironmentContext/
    /// PreferenceValues wrapping their subscripts in `usingActiveAccess`).
    private func metadataModelContext() -> _ModelContext<M> {
        var mc = _ModelContext(context: self)
        mc.access = ModelAccess.active ?? ModelAccess.current
        return mc
    }

    func onModify<T>(for path: KeyPath<M._ModelState, T>&Sendable, needsEveryChange: NeedsEveryChange? = nil, _ callback: @Sendable @escaping (_ finished: Bool, _ force: Bool) -> (() -> Void)?) -> @Sendable () -> Void {
        let key = generateKey()
        // A tracked property registers by index (resolved ONCE, here); a synthetic path
        // (storage, preference, memoize sentinel, parents) by key path. `-1` marks the latter.
        let index: Int = lock { trackedIndex(of: path) ?? -1 }
        let registered = lock { () -> Bool in
            // Destructed check in the SAME lock scope as the insert: teardown
            // flips the lifetime and drains `modifyCallbacks` under this lock,
            // so an entry registered through a pre-lock check-then-act gap
            // would never be fired with `finished == true` and would pin its
            // captures until the context deallocates. (`unprotected` is fine —
            // we hold the lock.)
            guard !unprotectedIsDestructed else { return false }
            if index >= 0 {
                propertyModifyCallbacks[index, default: [:]][key] = callback
            } else {
                modifyCallbacks[path, default: [:]][key] = callback
                if let needsEveryChange {
                    everyChangeReaders[path, default: [:]][key] = needsEveryChange
                }
            }
            return true
        }
        guard registered else {
            return {}
        }

        return { [weak self] in
            guard let self else { return }
            self.lock {
                if index >= 0 {
                    _ = self.propertyModifyCallbacks[index]?.removeValue(forKey: key)
                } else {
                    _ = self.modifyCallbacks[path]?.removeValue(forKey: key)
                    if self.everyChangeReaders[path]?.removeValue(forKey: key) != nil, self.everyChangeReaders[path]?.isEmpty == true {
                        self.everyChangeReaders[path] = nil
                    }
                }
            }
        }
    }

    override var typeDescription: String { String(describing: M.self) }

    override func storedPropertyName(of path: AnyKeyPath) -> String? {
        SwiftModel.propertyName(from: _modelSeed, anyPath: path)
    }

    override var selfPath: AnyKeyPath { \M.self }

    var model: M {
        // Start from _modelSeed (has correct `let` values, e.g. LockedValue counters),
        // then switch to .reference source so that reading tracked properties triggers
        // trackedRead → observation registration (required for Observed/mapHierarchy).
        // No lock needed: _modelSeed is written once during init (before the object is
        // reachable from other threads) and never modified afterward.
        var m = _modelSeed
        m.modelContext.setReference(reference)
        m.modelContext.access = ModelAccess.stampable
        return m
    }

    override var anyModelID: ModelID {
        reference.modelID
    }

    override var anyModel: any Model {
        model
    }

    override var anyModelWithoutAccess: any Model {
        var m = _modelSeed
        m.modelContext.setReference(reference)
        m.modelContext.access = nil
        return m
    }

    override func mapModel<T>(access: ModelAccess?, _ body: (any Model) throws -> T?) rethrows -> T? {
        try body(model.withAccessIfPropagateToChildren(access))
    }

    func updateContext<T: Model>(for model: inout T, at path: WritableKeyPath<M, T>){
        guard !isDestructed else { return }
        
        model.withContextAdded(context: self, containerPath: \M.self, elementPath: path, includeSelf: true)
    }

    // MARK: - Reconcile bookkeeping
    //
    // Every `updateContext*` entry point (one per container-property write) runs a traversal
    // that visits each element of the new value, registers the ones without a current context
    // and, at the end, tears down the registered children the traversal did not see. All of
    // this happens under the hierarchy lock, so the per-traversal state lives on the context.

    /// The child contexts this traversal has seen — every registered context the fast path
    /// confirmed as current, plus every context `childContext*` returned — keyed by the
    /// identity of the context's `Reference` (`AnyContext.referenceIdentity`), which the fast
    /// path has in hand without loading the context. The removal diff only asks "was this
    /// registered child visited?", and hashing an `ObjectIdentifier` is a few ns where a
    /// `ModelRef` costs an `AnyHashable` hash plus a key-path hash. Cleared by each
    /// `updateContext*` entry point; nested traversals (a container element's own collection
    /// property) share it, since the enclosing diff is what consumes it.
    ///
    /// `@exclusivity(unchecked)` on this and the three bucket-cache fields below: all four are
    /// only touched under the hierarchy lock, by plain get/set or a `Set.insert` that calls
    /// nothing back — no `_modify` is ever held open across a call — so the dynamic
    /// begin/end-access pair (a TLS lookup each) the compiler would otherwise emit on every
    /// element has nothing to catch. Same argument as `modeLifeTime`.
    @exclusivity(unchecked) private var seenChildren: Set<ObjectIdentifier> = []

    /// Position of the traversal's `children` bucket, resolved once per traversal instead of
    /// hashing the container key path (`children[containerPath]`) once per element. Keyed by
    /// the *identity* of the key-path object the traversal was started with — the object the
    /// visitor hands down for every element. `reconcileBucketKey` is the stored key object at
    /// that position, so a bucket that has moved is detected and re-resolved (only
    /// `removeChild` and teardown remove buckets, neither runs mid-traversal; a bucket created
    /// mid-traversal by the first registration is appended and shifts nothing).
    @exclusivity(unchecked) private var reconcileBucketPath: AnyKeyPath?
    @exclusivity(unchecked) private var reconcileBucketIndex: Int = -1
    @exclusivity(unchecked) private var reconcileBucketKey: AnyKeyPath?

    // A value holding a removed model is rejected as a whole, so that must be known before any
    // of its models is registered: a registered model that isn't stored would never be
    // activated, and the next write would remove it. Each reconcile therefore traverses the
    // new value once to check it, and then registers only what the check found to be new.

    /// Whether the running traversal only checks the new value (`checkingNewValue`). Lock held.
    @exclusivity(unchecked) private(set) var isCheckingNewValue = false
    /// Set by a checking traversal that came to a model it would have registered. Lock held.
    @exclusivity(unchecked) private var foundNewModel = false
    /// The registrations a checking traversal put off (`PendingRegistration`), or nil when it
    /// found one that takes a second traversal of the whole value. Lock held.
    @exclusivity(unchecked) private var pendingRegistrations: [AnyObject]?

    /// Runs `check`, a traversal of a new value that registers nothing. Returns whether the
    /// value is rejected: it holds a removed or frozen model. The flag for that is then left
    /// set, for the caller of `updateContext*` to report. Lock held.
    private func checkingNewValue(_ check: () -> Void) -> Bool {
        let saved = (isCheckingNewValue, foundNewModel, threadLocals.didReplaceModelWithDestructedOrFrozenCopy)
        isCheckingNewValue = true
        threadLocals.didReplaceModelWithDestructedOrFrozenCopy = false
        check()
        let isRejected = threadLocals.didReplaceModelWithDestructedOrFrozenCopy
        (isCheckingNewValue, foundNewModel) = (saved.0, saved.1)
        threadLocals.didReplaceModelWithDestructedOrFrozenCopy = isRejected || saved.2
        return isRejected
    }

    /// A checking traversal came to a model it would have registered. `registration` does so
    /// later without a second traversal, when the visitor can offer that. Lock held.
    func checkedNewModel<T: Model>(_ model: T, registration: @autoclosure () -> AnyObject?) {
        foundNewModel = true
        if holdsRemovedModel(model) {
            threadLocals.didReplaceModelWithDestructedOrFrozenCopy = true
        }
        if pendingRegistrations != nil {
            if let registration = registration() {
                pendingRegistrations!.append(registration)
            } else {
                pendingRegistrations = nil
            }
        }
    }

    /// Runs `body` with the bucket for `path` cached. Save/restore so a traversal nested in
    /// another (a container element's collection property) leaves the outer cache intact.
    /// Lock held.
    private func withReconcileBucket<R>(for path: AnyKeyPath, _ body: () -> R) -> R {
        let saved = (reconcileBucketPath, reconcileBucketIndex, reconcileBucketKey)
        reconcileBucketPath = path
        resolveReconcileBucket(for: path)
        defer { (reconcileBucketPath, reconcileBucketIndex, reconcileBucketKey) = saved }
        return body()
    }

    private func resolveReconcileBucket(for path: AnyKeyPath) {
        if let index = children.index(forKey: path) {
            reconcileBucketIndex = index
            reconcileBucketKey = children.keys[index]
        } else {
            reconcileBucketIndex = -1
            reconcileBucketKey = nil
        }
    }

    /// Index of the `children` bucket for `containerPath`, through the traversal cache when
    /// `containerPath` is the traversal's key-path object. Lock held.
    private func bucketIndexLocked(for containerPath: AnyKeyPath) -> Int? {
        guard containerPath === reconcileBucketPath else {
            return children.index(forKey: containerPath)
        }
        if reconcileBucketIndex < 0 || reconcileBucketIndex >= children.count || children.keys[reconcileBucketIndex] !== reconcileBucketKey {
            // The bucket was created by a registration earlier in this traversal, or moved.
            resolveReconcileBucket(for: containerPath)
            guard reconcileBucketIndex >= 0 else { return nil }
        }
        return reconcileBucketIndex
    }

    /// Whether the entry at `position` of the `containerPath` bucket is the context of the
    /// `Reference` with identity `referenceIdentity` — the registration check of the fast
    /// path. A positional identity match is exact: a context is only ever in a bucket while
    /// registered there, and its `Reference` has one live context. Lock held.
    private func isRegisteredLocked(referenceIdentity: ObjectIdentifier, position: Int, at containerPath: AnyKeyPath) -> Bool {
        guard let bucketIndex = bucketIndexLocked(for: containerPath) else { return false }
        return children.values[bucketIndex].values.withUnsafeBufferPointer { entries in
            position < entries.count && entries[position].referenceIdentity == referenceIdentity
        }
    }

    /// Position of `existing`, registered as `modelRef` under `containerPath` here, or nil
    /// when it is not — the hashed lookup the fast path falls back to when the element's
    /// registration record does not match (never registered here, registered in another
    /// parent since, or the record predates a removal that shifted it). Lock held.
    private func registeredPositionLocked(of existing: AnyContext, as modelRef: ModelRef, at containerPath: AnyKeyPath) -> Int? {
        guard let bucketIndex = bucketIndexLocked(for: containerPath) else { return nil }
        let bucket = children.values[bucketIndex]
        guard let position = bucket.index(forKey: modelRef), bucket.values[position] === existing else { return nil }
        return position
    }

    /// The registered children under `path` this traversal did not see — the removed ones.
    /// Lock held.
    private func unseenChildren(at path: AnyKeyPath) -> [AnyContext] {
        if !referencedChildren.isEmpty, let references = referencedChildren[path] {
            // A reference no longer stored under `path` is forgotten. Nothing to tear down.
            let kept = references.filter { _, entry in seenChildren.contains(entry.referenceIdentity) }
            referencedChildren[path] = kept.isEmpty ? nil : kept
        }
        guard let bucket = children[path] else { return [] }
        var removed: [AnyContext] = []
        for child in bucket.values where !seenChildren.contains(child.referenceIdentity) {
            removed.append(child)
        }
        return removed
    }

    /// Records a child just appended to the `containerPath` bucket as seen, and stores its
    /// registration position on its `Reference` when it shares this tree's lock (as for
    /// `myModelRef` — never written across locks). Lock held.
    /// When non-nil, every child a traversal registers is appended — so a write path that can't
    /// tell new elements from existing ones (an existential collection) activates only those.
    /// Set and consumed under the hierarchy lock by the caller of the traversal.
    @exclusivity(unchecked) var registeredChildrenCollector: [AnyContext]?

    /// Under `ModelOption.singleOwnership`, whether storing the live `child` under
    /// `containerPath` only points at it, so the caller must not register it as a child:
    /// it is already stored here as a reference, or it belongs to another anchored tree
    /// (reported). Lock held.
    private func storesAsReferenceLocked(_ child: AnyContext, at containerPath: AnyKeyPath, as modelRef: ModelRef, callbacks: inout [() -> Void]) -> Bool {
        guard enforcesSingleOwnership else { return false }
        // Not `referencedChildren[containerPath]?[modelRef]?.context`: Swift 6.4.2 debug builds
        // miscompile a weak field read through a chained nested-dictionary lookup whose inner
        // key is missing, loading garbage as the weak reference (a SIGBUS in
        // swift_weakLoadStrong under `SWIFT_MODEL_OWNERSHIP=single`).
        if let bucket = referencedChildren[containerPath], let entry = bucket[modelRef], entry.context === child {
            seenChildren.insert(child.referenceIdentity)
            return true
        }
        if child.isDepContext, child.lock === lock {
            // A dependency model already has its host and the models that injected it: a
            // property that stores it only points at it.
            referencedChildren[containerPath, default: [:]][modelRef] = ReferencedChild(referenceIdentity: child.referenceIdentity, context: child)
            seenChildren.insert(child.referenceIdentity)
            let place = storedPlaceName(at: containerPath, as: modelRef)
            let injector = child.lock { child.dependencyHolders.first?.parent ?? child.parents.first }?.typeDescription ?? "?"
            callbacks.append {
                child.reportOwnership(.dependencyStoredInProperty, model: child.typeDescription, places: [place, injector])
            }
            return true
        }
        if child.lock === lock {
            // Already owned elsewhere in this tree: this place only points at it, so the
            // model never has two parents. Inside a transaction it is a candidate owner if
            // the owner lets go before the end (a move); otherwise it is reported once the
            // write or transaction completes.
            guard !child.parents.isEmpty else { return false }
            referencedChildren[containerPath, default: [:]][modelRef] = ReferencedChild(referenceIdentity: child.referenceIdentity, context: child)
            seenChildren.insert(child.referenceIdentity)
            if threadLocals.postTransactions != nil {
                child.pendingMoves.append(PendingMove(holder: self, containerPath: containerPath, modelRef: modelRef))
            }
            let place = storedPlaceName(at: containerPath, as: modelRef)
            let weakChild = WeakParent(parent: child)
            let identity = child.referenceIdentity
            onPostTransaction(callbacks: &callbacks) { [self] callbacks in
                callbacks.append { [self] in
                    guard let child = weakChild.parent else { return }
                    let stillReferenced = lock { () -> Bool in
                        child.pendingMoves.removeAll { $0.holder == nil || $0.holder === self }
                        return isReferencedLocked(identity, at: containerPath)
                    }
                    guard stillReferenced, !child.isDestructed else { return }
                    child.reportOwnership(.secondOwner, model: child.typeDescription, places: child.owningPlaces + [place])
                }
            }
            return true
        }
        referencedChildren[containerPath, default: [:]][modelRef] = ReferencedChild(referenceIdentity: child.referenceIdentity, context: child)
        seenChildren.insert(child.referenceIdentity)
        let tree = child.rootParent.typeDescription
        let place = storedPlaceName(at: containerPath, as: modelRef)
        callbacks.append { [self] in
            reportOwnership(.crossTree, model: child.typeDescription, places: [tree, place])
        }
        return true
    }

    private func didRegisterLocked(_ child: AnyContext, at containerPath: AnyKeyPath) {
        seenChildren.insert(child.referenceIdentity)
        registeredChildrenCollector?.append(child)
        if child.lock === lock, let bucketIndex = bucketIndexLocked(for: containerPath) {
            child.setRegisteredPosition(children.values[bucketIndex].count - 1)
        }
    }

    /// Outcome of `childFastPathLocked` for one element.
    enum ChildFastPath<Child: Model> {
        /// Registered here under the container path with a current context — nothing to do.
        case upToDate
        /// A destructed or frozen copy; the caller records the diagnostic and skips it.
        case destructedOrFrozen
        /// Lazily registered with no context yet — skipped, see `registerLazyChild`.
        case lazyPending
        /// Needs `childContext*`. `existing` is the element's current context, if any.
        case needsRegistration(existing: Context<Child>?)
    }

    /// The per-element check every reconcile traversal starts with. Classifies the element
    /// from ONE locked read of its `Reference` (`reconcileSnapshot`) — no weak load of the
    /// context, no context retain, no hashing — then confirms it is registered under
    /// `containerPath` here by checking the bucket entry at the position its registration
    /// record names (`Reference._registeredPosition`) for identity. Everything that does not
    /// pass that check — a new element, one registered elsewhere, one whose record is stale,
    /// a destructed / frozen / lazily-pending / live-source element — takes the exact former
    /// classification below: `lifetime`, `hasLazyContextCreator`, `context` and a hashed
    /// registry lookup, which also refreshes the record. The former sequence cost four lock
    /// acquisitions, three weak loads and two `ModelRef` hashes per element, every element.
    ///
    /// `liveIsStale`: whether an element whose source is `.live` (internal direct access) must
    /// take the registration path even though its context is current. The anchoring traversals
    /// need that (`MakeInitialTransformer` can leave elements live); the collection write paths
    /// never receive live elements and, as before, do not check.
    ///
    /// **Lock held** — reads `existing.myModelRef` / `unprotectedLifetime`, which is only safe
    /// under the hierarchy lock the child shares (`existing.lock === lock`).
    func childFastPathLocked<Child: Model>(_ child: Child, at containerPath: AnyKeyPath, liveIsStale: Bool) -> ChildFastPath<Child> {
        let source = child.modelContext._source
        let reference = source.reference
        let snapshot = reference.reconcileSnapshot()
        let referenceIdentity = ObjectIdentifier(reference)

        if !source._isLive, !snapshot.isDestructed, snapshot.snapshotLifetime == nil, !snapshot.hasLazyContextCreator,
           snapshot.hierarchyLock === lock, snapshot.registeredPosition >= 0,
           isRegisteredLocked(referenceIdentity: referenceIdentity, position: snapshot.registeredPosition, at: containerPath) {
            // Registered here, and a registered context is by construction live and not
            // destructed (`removeChild` precedes `removeParent`; a parent's own teardown
            // empties `children` first).
            seenChildren.insert(referenceIdentity)
            return .upToDate
        }

        let liveContext = reference.context
        if !source._isLive {
            // `Model.lifetime` for a non-live source, with the hierarchy-lock re-entry that
            // `AnyContext.lifetime` would make elided for a child of this tree.
            let lifetime: ModelLifetime
            if let snapshotLifetime = snapshot.snapshotLifetime {
                lifetime = snapshotLifetime
            } else if let existing = liveContext {
                lifetime = existing.lock === lock ? existing.unprotectedLifetime : existing.lifetime
            } else {
                lifetime = snapshot.isDestructed ? .destructed : .initial
            }
            if lifetime.isDestructedOrFrozenCopy {
                // A reference may keep pointing at a model its owner removed.
                if isReferencedLocked(referenceIdentity, at: containerPath) {
                    seenChildren.insert(referenceIdentity)
                    return .upToDate
                }
                return .destructedOrFrozen
            }
            if snapshot.hasLazyContextCreator { return .lazyPending }
        }
        // `modelContext.context`: materialisation can only apply to a live source here — a
        // pending creator on a non-live element returned `.lazyPending` above.
        let existing = liveContext ?? (source._isLive ? reference.materializeLazyContext() : nil)
        if let existing, existing.lock === lock, let modelRef = existing.myModelRef,
           let position = registeredPositionLocked(of: existing, as: modelRef, at: containerPath) {
            reference.setRegisteredPosition(position)
            seenChildren.insert(referenceIdentity)
            if !(liveIsStale && source._isLive) {
                return .upToDate
            }
        }
        return .needsRegistration(existing: existing)
    }

    /// `childFastPathLocked`, taking the hierarchy lock unless the caller already holds it.
    func childFastPath<Child: Model>(_ child: Child, at containerPath: AnyKeyPath, hierarchyLockHeld: Bool, liveIsStale: Bool) -> ChildFastPath<Child> {
        if hierarchyLockHeld {
            return childFastPathLocked(child, at: containerPath, liveIsStale: liveIsStale)
        }
        return lock { childFastPathLocked(child, at: containerPath, liveIsStale: liveIsStale) }
    }

    /// Updates contexts for the elements of a `ModelContainer` property.
    ///
    /// **Must be called with the hierarchy lock held.** This method is always invoked from within
    /// `stateTransaction.modify`, which acquires the lock before calling the closure. The `lock { }`
    /// wrapper is intentionally absent to avoid a redundant re-entrant lock acquisition. Calling
    /// this method without holding the lock is a data race and must never happen.
    ///
    /// The `hierarchyLockHeld: true` flag passed to `withContextAdded` further eliminates O(N)
    /// per-element lock re-entries for the existing-elements fast path in `AnchorVisitor`.
    func updateContext<C: ModelContainer>(for container: inout C, at path: WritableKeyPath<M, C>) -> [AnyContext] {
        guard !isDestructed else { return [] }

        // Called from stateTransaction.modify — lock already held. No lock { } wrapper needed.
        seenChildren.removeAll(keepingCapacity: true)
        return withReconcileBucket(for: path) {
            typealias Visitor = AnchorVisitor<M, C, C>
            let savedRegistrations = pendingRegistrations
            pendingRegistrations = []
            let isRejected = checkingNewValue {
                var visitor = Visitor(value: container, context: self, containerPath: path, elementPath: \.self, hierarchyLockHeld: true)
                container.visit(with: &visitor, includeSelf: false)
            }
            let registrations = pendingRegistrations.flatMap { pending -> [PendingRegistration<Visitor>]? in
                let typed = pending.compactMap { $0 as? PendingRegistration<Visitor> }
                return typed.count == pending.count ? typed : nil
            }
            pendingRegistrations = savedRegistrations
            if isRejected { return [] }

            if let registrations {
                if !registrations.isEmpty {
                    var visitor = Visitor(value: container, context: self, containerPath: path, elementPath: \.self, hierarchyLockHeld: true)
                    for registration in registrations { registration.register(&visitor) }
                    container = visitor.value
                }
            } else {
                container.withContextAdded(context: self, containerPath: path, elementPath: \.self, includeSelf: false, hierarchyLockHeld: true)
            }
            return unseenChildren(at: path)
        }
    }

    /// Model-keypath transaction for undo restore of Model/ModelContainer-typed properties.
    /// The M-level `path` is used for value read/write (via `_modelSeed` live source, which
    /// routes Model/Container writes through `stateTransaction`). The `statePath` is used for
    /// explicit notifications for scalar writes that bypass `stateTransaction`.
    func transaction<Value, T>(at path: WritableKeyPath<M, Value>&Sendable, statePath: WritableKeyPath<M._ModelState, Value>&Sendable, isSame: ((Value, Value) -> Bool)?, modelContext: _ModelContext<M>, modify: (inout Value) throws -> T) rethrows -> T {
        // Lock-order inversion guard — see the matching comment in
        // `beginDirectWrite` and
        // the `transaction(_:)` variant below (line ~1201) for the full
        // rationale. Acquire `TestAccess.lock` BEFORE `context.lock` to
        // match the reader's order (`TestAccess → context`); without this
        // a concurrent `subscript._modify` on another thread can deadlock
        // against an in-flight transaction that holds `context.lock` and
        // then tries to acquire `TestAccess.lock` for its nested writes.
        let writeLockHolder = (modelContext.access ?? fallbackTestAccess)?.writeLockOwner ?? ModelAccess.current?.writeLockOwner  // lock only; `didModify` goes through `modelContext.invokeDidModify` below
        writeLockHolder?.acquireWriteLock()
        defer { writeLockHolder?.releaseWriteLock() }
        lock.lock()
        let result: T
        do {
            // Use _modelSeed directly (.live source) instead of model (.reference source).
            // .live source routes reads/writes directly to the state storage without going
            // through trackedRead/invokeDidModify — avoiding double-processing since
            // this function manually issues all post-write notifications below.
            var localModel = _modelSeed
            let oldValue = localModel[keyPath: path]
            result = try modify(&localModel[keyPath: path])

            if let isSame, isSame(localModel[keyPath: path], oldValue) {
                lock.unlock()
                return result
            }

            didModify()

            let activeAccessCallback = modelContext.invokeDidModify(at: statePath)

            // `statePath` always names a tracked property here (undo tracks backing paths).
            let index = trackedIndex(of: statePath) ?? -1
#if DEBUG
            let postLockCallbacks = index >= 0 ? buildPostLockCallbacksWithPropDesc(forProperty: index, path: statePath, tl: threadLocals) : nil
#else
            let postLockCallbacks = index >= 0 ? buildPostLockCallbacks(forProperty: index, tl: threadLocals) : nil
#endif
            lock.unlock()

            activeAccessCallback?()
            runPostLockCallbacks(postLockCallbacks)
        }
        return result
    }

    // MARK: - Tracked property read (direct _State access)

    /// The tracked read of the property at `index` on this live context: registers the
    /// access with every observer that wants it, projects the value out of
    /// `reference.state` under the hierarchy lock and returns it **by value**.
    ///
    /// `get` is the macro-generated projection (`{ $0.count }`) and `path` the property's
    /// key path, taken as an autoclosure: the production path with no `TestAccess`, debug
    /// collector never evaluates it, so the `\_State.prop` literal —
    /// one process-wide object that `_swift_getKeyPath` retains from every core — stays
    /// out of the read entirely. It is formed only for `activeAccess.willAccess`, which keys
    /// its bookkeeping by key path.
    ///
    /// Order of operations, and why:
    ///
    ///  1. **`ObservationRegistrar.access` first, before the value is read.** INVARIANT —
    ///     do not move it after the projection to shorten anything. Apple's
    ///     `withObservationTracking` records accesses during its body and installs the
    ///     observers only after the body returns, so a write that lands between a read
    ///     and the end of the body is missed by Apple's API whatever we do (SwiftModel's own
    ///     observers subscribe as they read, so they have no such window). What this order controls is the *width* of
    ///     that window: a first cut that registered after the unlock measured ~0.9 % of
    ///     read-before-write rounds stale with no `onChange` in a one-reader/one-writer
    ///     race, against ~0.03 % — Apple's floor, unchanged from before this change — with
    ///     the registration first. Apple's `@Observable` accessors register before returning
    ///     for the same reason. That race is not a unit test (it fails at the floor's rate);
    ///     this comment is the guard. The token arrives resolved (`token`, fetched by
    ///     `Reference.liveContextAndObserverToken` under the Reference's leaf lock in the
    ///     same window that loaded this context), so registering here costs no lock: the
    ///     registrar must not be called inside the hierarchy lock (it doubled the 2- and
    ///     4-thread cost of the shared-tree contention rows) and the read must not take
    ///     that lock twice.
    ///  2. Still outside the lock: memoize-produce short-circuit, then
    ///     `activeAccess.willAccess` (whose returned completion runs
    ///     inside the lock after the projection — it consumes the transition override).
    ///     These may take other locks (`TestAccess.lock`, a collector's), so they stay in
    ///     front of ours: the lock order `TestAccess.lock → context.lock` the write side
    ///     matches.
    ///  3. Under the lock: the projection, then `callback`, then unlock — the critical
    ///     section is exactly what it was.
    ///
    /// A plain getter rather than a `_read` coroutine, on purpose: the projection lands in
    /// a local before anything else happens, so the dynamic exclusivity access on
    /// `reference.state` begins and ends on that one line — neither `callback` nor
    /// `reportIssue` nor the caller ever runs while it is open. (The nested-coroutine form
    /// this replaced also heap-allocated its frame on every read.)
    ///
    /// `tl` is the caller's already-resolved `threadLocals`: one `pthread_getspecific`
    /// per read, passed down rather than re-fetched at every flag.
    @usableFromInline
    func trackedRead<T>(_ index: Int, token: AnyObject?, accessBox: _ModelAccessBox, tl: ThreadLocals, get: (M._ModelState) -> T, path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        var callback: (() -> Void)? = nil
        // Skip every observer while memoize's dirty-recompute is running `produce()` —
        // its reads must not leak to whatever outer observation is currently active
        // (SwiftUI body's `withObservationTracking`, a `ViewAccess` from `$model.debug`,
        // a debug collector, a `TestAccess`). Memoize's own dependency tracking is
        // unaffected because the dirty branch doesn't re-track here — the scheduled
        // `performUpdate` does, and it is not flagged.
        // See `ThreadLocals.isInsideMemoizeProduce`.
        if !tl.isInsideMemoizeProduce {
            let cachedActive = ModelAccess.active
            let access = accessBox._reference?.access ?? ModelAccess.current
            let activeAccess = cachedActive ?? access

            // 1. Register the access — BEFORE the read (see the invariant above). `token` is
            // nil exactly when `useObservationRegistrar` is false.
            if let token, !tl.skipsObservationRegistrar,
               #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
                currentThreadObservationRegistrar.access(
                    _StateObserver<M._ModelState>(),
                    keyPath: unsafeDowncast(token, to: KeyPath<_StateObserver<M._ModelState>, AnyHashable>.self)
                )
            }

            if let activeAccess {
                callback = activeAccess.willAccess(from: self, at: unsafeBitCast(path(), to: (WritableKeyPath<M._ModelState, T> & Sendable).self))
            } else if isTesting, let fallback = fallbackTestAccess {
                // A handle kept from before the model joined a tested tree: the test still
                // reads live state through it. `isTesting` keeps production off this path.
                fallback.willAccessWithoutHandleAccess(from: self, at: path())
            }
        }

        lock.lock()
        let value: T
        var readAfterResetRemovedAt: UInt64?
        if unprotectedIsDestructed {
            tl.transitionOverrideValue = nil
            // clear() stores genesis into state (or leaves state valid when !_hasGenesis),
            // so reference.state is always safe to read here. Report an issue only when
            // there is no genesis — that means the model was destructed without ever being
            // anchored, which is a bug in the caller (e.g. a background performUpdate).
            if reference._stateCleared, !reference._hasGenesis {
                reportModelUseIssue("Reading from a fully destructed \(modelTypeName(M.self)) model\(propertyLabel(path())) with no last-seen snapshot.", .read)
            }
            value = get(reference.state)
            if reference._stateCleared {
                readAfterResetRemovedAt = reference._resetAfterTimeToLive
            }
        } else if let override = tl.transitionOverrideValue, let typed = override as? T {
            value = typed
        } else {
            value = get(reference.state)
        }
        callback?()
        lock.unlock()
        if let removedAt = readAfterResetRemovedAt {
            reportReadAfterReset(M.self, path(), removedAt: removedAt)
        }
        return value
    }

    // MARK: - Synthetic path observation helpers (for storage/preference/parents)

    /// Registers access with the ObservationRegistrar for a synthetic `_StateObserver` keypath.
    /// Used by `willAccessStorage`, `willAccessPreference`, and `willAccessParents` to drive
    /// SwiftUI / Observed {} observation without needing Model to conform to Observable.
    @available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *)
    func willAccessSyntheticPath<T>(_ kp: @autoclosure () -> KeyPath<_StateObserver<M._ModelState>, T>) {
        // Skip everything while memoize's dirty-recompute is running `produce()` —
        // its reads must not leak to whatever outer observation is currently active
        // (SwiftUI body's `withObservationTracking`, a `ViewAccess` from
        // `$model.debug`, etc.). See `ThreadLocals.isInsideMemoizeProduce`.
        // Also skip inside a `withUntrackedModelReads` scope — synthetic-path reads
        // (memoize keys, environment, preference, parents) register no dependencies there.
        let tl = threadLocals
        if tl.isInsideMemoizeProduce || tl.untrackedReads { return }
        guard useObservationRegistrar, !tl.skipsObservationRegistrar else { return }
        let observer = _StateObserver<M._ModelState>()
        currentThreadObservationRegistrar.access(observer, keyPath: kp())
    }

    /// Fires ObservationRegistrar willSet/didSet for a synthetic `_StateObserver` keypath.
    /// Supports batching via `pendingObservationNotifications`. Does NOT handle activeAccess
    /// callbacks — callers handle those separately via `modelContext.invokeDidModify(at:)`.
    @available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *)
    func invokeDidModifySyntheticPath<T>(_ kp: @autoclosure () -> KeyPath<_StateObserver<M._ModelState>, T>) {
        guard useObservationRegistrar else { return }
        let observer = _StateObserver<M._ModelState>()
        // Key paths are immutable once built; the registrar only hashes and compares it.
        nonisolated(unsafe) let observerKP = kp()
        let useMain = useMainThreadObservation

        // Fire background registrar synchronously on the mutating thread; optionally also
        // fire the main registrar via `mainCallQueue` (which runs the closure inline when
        // already on main, or enqueues onto `@MainActor` otherwise). Skipping the main work
        // entirely when `useMain` is false avoids the @MainActor hop — required on platforms
        // where @MainActor doesn't drain (Android), and a useful opt-out on Apple platforms
        // when there is no SwiftUI/UIKit/AppKit consumer.
        let notify: @Sendable () -> Void = { [self] in
            self.backgroundObservationRegistrar?.willSet(observer, keyPath: observerKP)
            self.backgroundObservationRegistrar?.didSet(observer, keyPath: observerKP)
            if useMain, let mainReg = self.mainObservationRegistrar {
                self.mainCallQueue {
                    mainReg.willSet(observer, keyPath: observerKP)
                    mainReg.didSet(observer, keyPath: observerKP)
                }
            }
        }

        if threadLocals.pendingObservationNotifications != nil {
            threadLocals.pendingObservationNotifications!.append(notify)
        } else {
            notify()
        }
    }

    // MARK: - Direct access helpers (for _ModelSourceBox subscripts)

    /// How a direct `_State` write completes. Decided under `lock` before the caller's
    /// mutation runs (`beginDirectWrite`) and acted on after it (`endDirectWrite`).
    enum DirectWriteMode {
        /// Live model: the value is written back and observers are notified.
        case live
        /// Destructed but not yet cleared: the value is written back, nobody is notified.
        case destructedSilent
        /// Destructed and cleared: the write is intentionally dropped.
        case dropped
    }

    /// What `beginDirectWrite` hands its caller for the duration of a direct write: the
    /// locks and scope it took, and how the write is to complete.
    ///
    /// The shape exists so that the write's yield happens in the *caller's* coroutine
    /// (`_ModelSourceBox`'s write `_modify`). The previous design had that `_modify` yield
    /// into a second `_modify` on `Context`, which cost every write:
    ///   • a second heap-allocated coroutine frame — a generic `_modify` cannot size its
    ///     frame statically, so each one is a `swift_coroFrameAlloc` (malloc + free; on the
    ///     current allocator the free alone includes a `mach_absolute_time` call);
    ///   • a heap-boxed closure for the sameness check — `isSame` had to cross a coroutine
    ///     boundary, and a closure argument to a coroutine is not stack-promoted even when
    ///     non-escaping, so the `Equatable` overload's `==` thunk (which captures `T`'s
    ///     witness table) was a `swift_allocObject` + `free` per write.
    /// With the caller yielding its own local there is one coroutine per write, and the
    /// `Equatable` overload compares with a direct `==`.
    ///
    /// Deliberately *not* generic over the property type: the value being written stays a
    /// plain local in the caller's frame. A first cut carried `value`/`oldValue` in a
    /// `Frame<T>`, and every unspecialised caller then instantiated that struct's metadata
    /// through the runtime's locked cache three times per write (its `init`, the `defer`
    /// borrowing it, the caller's copy) — a tenth of the write. Also why the `defer` that
    /// closes the write captures this `let` and nothing else: a `var` captured across a
    /// yield is boxed on the heap.
    struct DirectWriteScope {
        /// The access this write notifies (`finishWrite` → `didModify`). See the two-term
        /// resolution in `beginDirectWrite`; not the same thing as `writeLockHolder`.
        let activeAccess: ModelAccess?
        let writeLockHolder: ModelAccess?
        let mode: DirectWriteMode
    }

    /// Opens a direct write: takes the access write lock, takes `lock` and decides the `DirectWriteMode`. Returns with `lock` HELD. The
    /// caller then reads the current value out of `reference.state`, mutates a local copy
    /// (typically by yielding it) and calls `endDirectWrite` — and must
    /// `defer { closeDirectWrite(scope) }` right after this call so the outer lock and scope
    /// are released even if its access is abandoned mid-yield.
    ///
    /// The value round-trips through a local rather than being yielded straight out of
    /// `reference.state[keyPath: …]`: that would hold an *exclusive* dynamic borrow on
    /// `reference.state` for the whole of the user's mutation, and any access on
    /// `reference.state` from inside the expression — `m.x = m.y + 1`, or the
    /// optional-chained `m.x?.field = m.x.map { … }` pattern — would trip Swift's law of
    /// exclusivity with a fatal "Simultaneous accesses to 0x…, but modification requires
    /// exclusive access" trap. The copy ends the borrow before the yield; the write-back
    /// re-acquires it briefly for a single store.
    @inline(__always)
    func beginDirectWrite(accessBox: _ModelAccessBox) -> DirectWriteScope {
        // Lock-order inversion guard. The writer's `activeAccessCallback` (which
        // appends to `TestAccess.valueUpdates` and updates `lastState`) runs AFTER
        // `lock.unlock()` in `finishWrite`, and acquires `TestAccess.lock` at that time.
        // Readers (predicate evaluators) hold `TestAccess.lock` and then take
        // `context.lock` — opposite order. Without serialization the reader can
        // observe the new `reference.state` (after our `lock.unlock()`) before
        // `TestAccess.valueUpdates` has the corresponding entry, miss the entry in
        // its clearing pass, and leave it surviving to end-of-test exhaustion.
        // Taking the access's write lock BEFORE the context lock matches the
        // reader's order and closes the window. No-op when `activeAccess` is nil
        // (production) or a non-test `ModelAccess` (View/AccessCollector — they
        // don't queue state behind the reference write).
        //
        // The chain is resolved once here and carried in the scope: `finishWrite` reuses
        // it as the active access, so the two task-locals are read once per write.
        // Two different resolutions off one chain walk, and they must NOT be conflated:
        //
        // `activeAccess` is the access this write NOTIFIES (`finishWrite` → `didModify`) —
        // the first access in the chain, probe or not. `ViewAccess` (SwiftUI's re-render
        // signal), and `AccessCollector` both learn about writes this way,
        // so narrowing it drops observation on the floor.
        //
        // `writeLockHolder` is the access whose write LOCK is taken before `lock`, and it
        // must skip non-owning accesses (`writeLockOwner`) — a probe standing as `active`
        // used to terminate the chain at itself, so the write took no A and then took B,
        // inverting the order against every other writer. See `ModelAccess.writeLockOwner`.
        // The `?? ModelAccess.current` tail is what a probe falls through to, and it is the
        // same instance the nested resolutions inside this write will pick, which is what
        // makes the recursive re-entry work.
        let activeAccess = ModelAccess.active ?? accessBox._reference?.access ?? ModelAccess.current ?? fallbackTestAccess
        let writeLockHolder = activeAccess?.writeLockOwner ?? ModelAccess.current?.writeLockOwner
        writeLockHolder?.acquireWriteLock()
        lock.lock()
        let mode: DirectWriteMode
        if unprotectedIsDestructed {
            if reference._stateCleared {
                if !reference._hasGenesis {
                    reportModelUseIssue("Modifying a fully destructed \(modelTypeName(M.self)) model with no last-seen snapshot.", .write)
                }
                mode = .dropped
            } else {
                mode = .destructedSilent
            }
        } else {
            mode = .live
        }
        return DirectWriteScope(activeAccess: activeAccess, writeLockHolder: writeLockHolder, mode: mode)
    }

    /// Completes a direct write opened by `beginDirectWrite`: writes `value` back (unless
    /// dropped), releases `lock`, and — for a live model whose value actually changed —
    /// notifies observers through `finishWrite`. `isSame` is the caller's verdict on `value`
    /// vs `oldValue` (`==` for `Equatable`, `false` when there is nothing to compare with);
    /// a same-value write releases the lock and notifies nobody, exactly as before.
    ///
    /// `oldValue` is pinned until this returns for the same reason the old `_modify` held it
    /// past the yield with `_fixLifetime`: its deinit must not run while `reference.state`
    /// is briefly held for the store.
    ///
    /// `index` is the property's index, `set` the macro-generated write-back
    /// (`{ $0.count = $1 }`) and `path` its key path as an autoclosure — evaluated only
    /// for a `TestAccess` / collector, or for the Debug-only property description.
    @inline(__always)
    func endDirectWrite<T>(_ scope: DirectWriteScope, index: Int, value: T, oldValue: T, isSame: Bool, set: (inout M._ModelState, T) -> Void, path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) {
        defer { _fixLifetime(oldValue) }
        switch scope.mode {
        case .dropped:
            // Already isolated from `reference.state`: nothing is written back.
            lock.unlock()
        case .destructedSilent:
            set(&reference.state, value)
            lock.unlock()
        case .live:
            set(&reference.state, value)
            if isSame {
                lock.unlock()
                return
            }
            finishWrite(index: index, activeAccess: scope.activeAccess, tl: threadLocals, path: path())
        }
    }

    /// Releases what `beginDirectWrite` took *outside* `lock`: the background-call scope
    /// (draining it) and the access write lock, in that order — the order the two `defer`s
    /// of the old `_modify` unwound in. Callers run this from a `defer` registered right
    /// after `beginDirectWrite`, so it also runs when the access is abandoned mid-yield;
    /// `lock` itself is released only by `endDirectWrite`, as before.
    @inline(__always)
    func closeDirectWrite(_ scope: DirectWriteScope) {
        scope.writeLockHolder?.releaseWriteLock()
    }

    /// Whole-value assignment of the property at `statePath` — the `set` accessor's
    /// counterpart to the caller-yielded `beginDirectWrite`/`endDirectWrite` pair. Plain
    /// assignment is the most common write in application code (`isLoading = true`) and
    /// never needs a yield, so it is a plain function: no coroutine, no frame allocation.
    /// `isSame` is non-escaping (a plain `(T, T) -> Bool`, never optional), so the
    /// `Equatable` overload's `==` costs no heap allocation here either.
    func setValue<T>(_ newValue: T, index: Int, isSame: (T, T) -> Bool, accessBox: _ModelAccessBox, get: (M._ModelState) -> T, set: (inout M._ModelState, T) -> Void, path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) {
        let scope = beginDirectWrite(accessBox: accessBox)
        defer { closeDirectWrite(scope) }
        let oldValue: T = get(reference.state)
        endDirectWrite(scope, index: index, value: newValue, oldValue: oldValue, isSame: isSame(newValue, oldValue), set: set, path: path())
    }

    /// Key-path forms of the direct write, for the parameter-pack (tuple property) overload
    /// of `_ModelSourceBox`'s write subscript: SILGen (Swift 6.3) crashes lowering the
    /// caller-owned yield, and any apply with a `(repeat each T)` argument (the closure
    /// projection / write-back the scalar overloads use), so tuple properties come here with
    /// their key path and index, where `T` is an ordinary generic parameter and the
    /// projection closures are formed locally. The coroutine form still pays the second
    /// coroutine frame and the heap-boxed `isSame` closure that the scalar overloads no
    /// longer do; tuple properties are rare enough for that to be fine.
    subscript<T>(yieldingStatePath statePath: WritableKeyPath<M._ModelState, T>, index index: Int, isSame isSame: (T, T) -> Bool, accessBox accessBox: _ModelAccessBox) -> T {
        _read { fatalError() }
        _modify {
            let scope = beginDirectWrite(accessBox: accessBox)
            defer { closeDirectWrite(scope) }
            var value: T = reference.state[keyPath: statePath]
            let oldValue = value
            yield &value
            endDirectWrite(scope, index: index, value: value, oldValue: oldValue, isSame: isSame(value, oldValue), set: { $0[keyPath: statePath] = $1 }, path: statePath)
        }
    }

    /// See the subscript above.
    func setValue<T>(_ newValue: T, statePath: WritableKeyPath<M._ModelState, T>, index: Int, isSame: (T, T) -> Bool, accessBox: _ModelAccessBox) {
        setValue(newValue, index: index, isSame: isSame, accessBox: accessBox, get: { $0[keyPath: statePath] }, set: { $0[keyPath: statePath] = $1 }, path: statePath)
    }

    /// Shared tail of every direct `_State` write (`endDirectWrite` — behind both the
    /// caller-yielded `_modify` and `setValue` — and `stateTransaction`): bumps the
    /// modification count, captures the access notification, builds the post-lock
    /// callbacks, releases `lock`, fires the registrar, then runs the callbacks. Entered
    /// with `lock` held; returns with it released.
    ///
    /// **The registrar fires after `lock` is released.** Apple's `ObservationRegistrar`
    /// `willSet`/`didSet` are the bulk of a write's critical section — each takes the
    /// registrar's own `os_unfair_lock` and walks its `Set<AnyKeyPath>` bookkeeping, and
    /// `willSet` dispatches every one-shot `onChange` synchronously — and none of it needs
    /// the hierarchy lock: the tree's registrar pair is an immutable `let` chain, the
    /// observer token is guarded by `reference.lock` (see `_observerTokens`), and whether
    /// the main registrar exists is a `Bool` read while the lock is still held (the
    /// registrar itself is write-once, so it is read lock-free afterwards — see
    /// `mainObservationRegistrarOnceCreated`). Writers to different children of one tree
    /// therefore serialise only on the projection, the write-back, `didModify` and the
    /// callback capture. What an observer sees is unchanged:
    ///   - The value is already written back (`endDirectWrite` / `stateTransaction` store
    ///     before calling here), exactly as before — the registrar always fired after the
    ///     store, under the lock. A one-shot registration made before the store is notified;
    ///     one made after it has already read the new value. No update can be lost: every
    ///     read that registers after `willSet` projects after the store. The one new
    ///     interleaving is a reader on another thread that projects the new value in the
    ///     window between `unlock` and `willSet` and then receives a notification for a
    ///     change it has already read — a spurious wake, benign under one-shot semantics.
    ///   - Same-value writes still notify nobody: the `isSame` verdict is taken under the
    ///     lock by the callers, and this function is not entered for them.
    ///   - On the main thread the strict `willSet → drain → didSet` sequence for both
    ///     registrars is preserved verbatim; main is sequential, so releasing the lock first
    ///     is invisible to it. Off main, the main registrar is still bundled through
    ///     `MainCallQueue.notifyRegistrar` after the store.
    ///   - The relative order registrar → access callback → post-lock callbacks is the same
    ///     as before.
    ///   - The batched (`_withBatchedUpdates`) path is untouched: it appends the bundle
    ///     under the lock and drains later.
    ///
    /// `activeAccess` is the caller's resolved `ModelAccess.active ?? accessBox._reference?.access
    /// ?? ModelAccess.current` chain — the same value it took the write lock on — and `tl` its
    /// `threadLocals` handle, so the two task-locals and the TLS slot are each read once per write.
    ///
    /// `path` is the property's key path as an autoclosure: formed for a `TestAccess` /
    /// collector's `didModify`, and — in Debug builds — for the property description that
    /// `observeModifications(debug:)` prints; the observer-less Release write never
    /// evaluates it.
    ///
    /// `_StateObserver` stands in for the model instance on the registrar calls (no Model
    /// value needed); `activeAccess.didModify(from:at:)` serves `TestAccess` / collectors.
    private func finishWrite<T>(index: Int, activeAccess: ModelAccess?, tl: ThreadLocals, path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) {
        didModify()

        // The access callback is the only consumer of the key path, and of its `& Sendable`
        // view. Forming the literal is a `_swift_getKeyPath` (retaining a process-wide
        // object); forming the view (`unsafeBitCast` to a protocol composition) costs an
        // existential metadata lookup, and holding it in an `Optional` a second lookup plus
        // an opaque copy — so both happen only when there is an access to hand it to.
        // Captured under the lock: `TestAccess.didModify` reads `modificationCount` for its
        // write-ordering sequence number.
        let activeAccessCallback: (() -> Void)?
        if let activeAccess {
            activeAccessCallback = activeAccess.didModify(from: self, at: unsafeBitCast(path(), to: (WritableKeyPath<M._ModelState, T> & Sendable).self))
        } else {
            activeAccessCallback = nil
        }
#if DEBUG
        let postLockCallbacks = buildPostLockCallbacksWithPropDesc(forProperty: index, path: path(), tl: tl)
#else
        let postLockCallbacks = buildPostLockCallbacks(forProperty: index, tl: tl)
#endif

        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *), useObservationRegistrar {
            let observer = _StateObserver<M._ModelState>()
            // Coalescing key for `MainCallQueue.notifyRegistrar` (off-main / batched
            // branches only): the token is per (context, property) already, but the
            // queue keys on (contextID, token identity) so it never has to hash a key path.
            let contextID = UInt(bitPattern: ObjectIdentifier(self))
            let useMain = useMainThreadObservation
            // Resolved once per write — the box → pair → background chain is immutable and
            // non-nil whenever `useObservationRegistrar` holds, so one borrowed read serves
            // willSet and didSet alike (no `Optional` of the resilient registrar to copy).
            let backgroundReg = backgroundObservationRegistrarMakingIfNeeded

            if tl.pendingObservationNotifications != nil {
                // Batched: the mutation has already happened by the time we drain the pending
                // list, so strict willSet-before-mutation is unreachable for either registrar.
                // Fire both as post-mutation bundles. Main goes through `mainCallQueue` which
                // runs inline if we drain on main, otherwise enqueues onto `@MainActor`.
                // The token is fetched under the lock here — hierarchy lock → Reference lock
                // is the established order.
                nonisolated(unsafe) let observerKP = unsafeDowncast(
                    reference.observerToken(of: self, index),
                    to: KeyPath<_StateObserver<M._ModelState>, AnyHashable>.self
                )
                tl.pendingObservationNotifications!.append {
                    backgroundReg.willSet(observer, keyPath: observerKP)
                    backgroundReg.didSet(observer, keyPath: observerKP)
                    if useMain, let mainReg = self.mainObservationRegistrar {
                        // Inline when the batch drains on main; coalesced per
                        // (context, property) when it drains off main — see
                        // `MainCallQueue.notifyRegistrar`.
                        self.mainCallQueue.notifyRegistrar(mainReg, contextID: contextID, keyPath: observerKP)
                    }
                }
                lock.unlock()
            } else {
                // Ordering rule for the main registrar:
                //   - When already on the main thread, the strict `willSet → didSet` pair
                //     fires synchronously on the mutating thread (matches the
                //     pre-dual-registrar behaviour and what `withObservationTracking`'s
                //     `onChange` semantically expects).
                //   - When off the main thread we have to bridge via `mainCallQueue`, which
                //     `@MainActor`-enqueues async. The main registrar's `willSet/didSet`
                //     therefore fire as a bundle *after* the mutation. Strict
                //     willSet-before-mutation isn't reachable here without blocking the
                //     mutating thread.
                // The background registrar always fires synchronously on the mutating thread.
                let mainOnMain = useMain && isOnMainThread
                // `_main` is lock-published: decide whether it exists while `lock` is still
                // held, as a `Bool` — carrying the registrar itself past the unlock would
                // copy the resilient value (see `unprotectedHasMainObservationRegistrar`).
                let hasMain = useMain && unprotectedHasMainObservationRegistrar
                lock.unlock()

                // The per-context identity token for this property (see `_observerTokens`),
                // fetched under the Reference's leaf lock alone — the same lock, taken the
                // same way, as a tracked read's `liveContextAndObserverToken`.
                nonisolated(unsafe) let observerKP = unsafeDowncast(
                    reference.observerToken(of: self, index),
                    to: KeyPath<_StateObserver<M._ModelState>, AnyHashable>.self
                )
                // willSet eagerly so background — and main when already on main — see the
                // notification synchronously; didSet after the (main-only) drain — the
                // sequence a `defer` used to produce, written out inline so the
                // `_StateObserver<M._ModelState>: Observable` witness table and the registrar
                // metadata are resolved once per write rather than once here and again in
                // the defer's separate function.
                backgroundReg.willSet(observer, keyPath: observerKP)
                if hasMain {
                    // Observed non-nil under the lock above, so this unlocked read is of a
                    // write-once value — see `mainObservationRegistrarOnceCreated`.
                    let mainReg = mainObservationRegistrarOnceCreated
                    if mainOnMain {
                        // Synchronous on the mutating (main) thread: strict ordering, with
                        // the main queue drained between the pair as before.
                        mainReg.willSet(observer, keyPath: observerKP)
                        mainCallQueue.drainIfOnMain()
                        backgroundReg.didSet(observer, keyPath: observerKP)
                        mainReg.didSet(observer, keyPath: observerKP)
                    } else {
                        backgroundReg.didSet(observer, keyPath: observerKP)
                        // Off-main: bundle main `willSet/didSet` onto `@MainActor`,
                        // coalesced per (context, property) between drains — one
                        // pair per property however many writes land while main
                        // is busy. Safe because Apple's observation is one-shot
                        // per registration; see `MainCallQueue.notifyRegistrar`.
                        mainCallQueue.notifyRegistrar(mainReg, contextID: contextID, keyPath: observerKP)
                    }
                } else {
                    if mainOnMain {
                        // `drainIfOnMain` is a no-op off the main thread; skipping the call
                        // there saves its own `Thread.isMainThread` query.
                        mainCallQueue.drainIfOnMain()
                    }
                    backgroundReg.didSet(observer, keyPath: observerKP)
                }
            }
        } else {
            lock.unlock()
            if useMainThreadObservation, tl.pendingObservationNotifications == nil {
                mainCallQueue.drainIfOnMain()
            }
        }

        activeAccessCallback?()
        runPostLockCallbacks(postLockCallbacks)
    }

    /// Transaction-based modification of a tracked property: `modify` runs on a local copy
    /// under the lock, the result is written back, and observers are notified through
    /// `finishWrite` unless `isSame`. Used by the `@Model` / `ModelContainer` / collection
    /// write paths (child-context management happens inside `modify`) and by undo restore.
    ///
    /// `index` is the property's index, `get`/`set` its projection and write-back; `path`
    /// (autoclosure) is formed only where a key path is needed — see `finishWrite`.
    func stateTransaction<Value>(index: Int, isSame: (Value, Value) -> Bool, accessBox: _ModelAccessBox, get: (M._ModelState) -> Value, set: (inout M._ModelState, Value) -> Void, path: @autoclosure () -> WritableKeyPath<M._ModelState, Value>, modify: (inout Value) throws -> Void) rethrows {
        // See the matching comment in `beginDirectWrite`.
        // Take the access's write lock BEFORE the context lock so we match the reader's
        // lock order (TestAccess.lock → context.lock) and writers don't race the
        // valueUpdates append against a concurrent predicate evaluation.
        // Two different resolutions off one chain walk, and they must NOT be conflated:
        //
        // `activeAccess` is the access this write NOTIFIES (`finishWrite` → `didModify`) —
        // the first access in the chain, probe or not. `ViewAccess` (SwiftUI's re-render
        // signal), and `AccessCollector` both learn about writes this way,
        // so narrowing it drops observation on the floor.
        //
        // `writeLockHolder` is the access whose write LOCK is taken before `lock`, and it
        // must skip non-owning accesses (`writeLockOwner`) — a probe standing as `active`
        // used to terminate the chain at itself, so the write took no A and then took B,
        // inverting the order against every other writer. See `ModelAccess.writeLockOwner`.
        // The `?? ModelAccess.current` tail is what a probe falls through to, and it is the
        // same instance the nested resolutions inside this write will pick, which is what
        // makes the recursive re-entry work.
        let activeAccess = ModelAccess.active ?? accessBox._reference?.access ?? ModelAccess.current ?? fallbackTestAccess
        let writeLockHolder = activeAccess?.writeLockOwner ?? ModelAccess.current?.writeLockOwner
        writeLockHolder?.acquireWriteLock()
        defer { writeLockHolder?.releaseWriteLock() }
        lock.lock()
        if unprotectedIsDestructed {
            // Removed since the caller found it alive. `modify` must not run: it registers and
            // removes child contexts, and this context has let go of its children for good. The
            // old child was no longer found among them (an assertion failure in debug builds),
            // and a new one was attached to a removed model.
            if reference._stateCleared, !reference._hasGenesis {
                reportModelUseIssue("Modifying a fully destructed \(modelTypeName(M.self)) model\(propertyLabel(path())) with no last-seen snapshot.", .write)
            }
            lock.unlock()
        } else {
            let oldValue = get(reference.state)
            var value = oldValue
            try modify(&value)
            set(&reference.state, value)

            if isSame(value, oldValue) {
                lock.unlock()
                return
            }

            finishWrite(index: index, activeAccess: activeAccess, tl: threadLocals, path: path())
        }
    }

    /// Key-path form of `stateTransaction(index:…)` for callers that hold only a key path
    /// (undo restore of a scalar property). Resolves the index once through the per-context
    /// table; `statePath` must name a tracked property.
    func stateTransaction<Value>(at statePath: WritableKeyPath<M._ModelState, Value>, isSame: (Value, Value) -> Bool, accessBox: _ModelAccessBox, modify: (inout Value) throws -> Void) rethrows {
        guard let index = lock({ trackedIndex(of: statePath) }) else {
            preconditionFailure("SwiftModel: stateTransaction(at:) on a key path that is not a tracked property — this is a bug in SwiftModel.")
        }
        try stateTransaction(index: index, isSame: isSame, accessBox: accessBox, get: { $0[keyPath: statePath] }, set: { $0[keyPath: statePath] = $1 }, path: statePath, modify: modify)
    }

#if DEBUG
    /// Builds post-lock callbacks for a regular property write, including a property-name
    /// description for `observeModifications(debug:)` trigger output.
    ///
    /// Resolves the property name eagerly inside the lock via Mirror + property name cache.
    /// Safe: _modelSeed uses .live source (no observation side-effects during Mirror traversal),
    /// and the propertyName cache lock ordering (context lock → cache lock) is consistent here.
    private func buildPostLockCallbacksWithPropDesc<T>(forProperty index: Int, path statePath: WritableKeyPath<M._ModelState, T>, tl: ThreadLocals) -> [() -> Void]? {
        let name: String? = usingActiveAccess(nil) {
            propertyName(from: _modelSeed, path: M._modelStateKeyPath.appending(path: statePath))
        }
        let desc: (@Sendable () -> String?)?
        if let name {
            desc = { name }
        } else {
            desc = nil
        }
        return buildPostLockCallbacks(forProperty: index, propertyDescription: desc, tl: tl)
    }
#endif

    /// Builds the post-lock callbacks array for a tracked-property modification — the
    /// index-keyed twin of `buildPostLockCallbacks(for:kind:…)` below, which serves the
    /// synthetic paths. Returns nil when there is nothing to do, avoiding the array
    /// allocation entirely. Must be called while the context lock is held.
    private func buildPostLockCallbacks(forProperty index: Int, propertyDescription: (@Sendable () -> String?)? = nil, tl: ThreadLocals) -> [() -> Void]? {
        // Fast path: nothing to build when no observer of any kind is registered and we're
        // not inside a batched transaction. Two plain loads, then an `Int` hash only once
        // this context is known to hold `onModify` callbacks on some property.
        if anyModificationActiveCount == 0 && tl.postTransactions == nil {
            guard hasPropertyModifyCallbacks, propertyModifyCallbacksStore?[index] != nil else {
                return nil
            }
        }
        var postLockCallbacks: [() -> Void] = []
        onPostTransaction(callbacks: &postLockCallbacks) { postCallbacks in
            if let callbacks = self.propertyModifyCallbacks[index] {
                for callback in callbacks.values {
                    if let postCallback = callback(false, false) {
                        postCallbacks.append(postCallback)
                    }
                }
            }
            // Respect per-property exclusions: `@ModelExcluded(.modifications)` and the
            // deprecated `excludeFromModifications()`.
            if !self.isModificationExcluded(index) {
                self.didModify(callbacks: &postCallbacks, kind: .properties, depth: 0, origin: self, propertyDescription: propertyDescription)
            }
        }
        return postLockCallbacks
    }

    /// Builds the post-lock callbacks array for a synthetic-path modification (context /
    /// preference storage). Tracked properties use `buildPostLockCallbacks(forProperty:…)`.
    /// Returns nil when there is nothing to do, avoiding the array allocation entirely.
    /// Must be called while the context lock is held.
    private func buildPostLockCallbacks(for path: PartialKeyPath<M._ModelState>, kind: ModificationKind, propertyDescription: (@Sendable () -> String?)? = nil, skipModification: Bool = false, tl: ThreadLocals = threadLocals) -> [() -> Void]? {
        // Fast path: nothing to build when no observer of any kind is registered and we're
        // not inside a batched transaction. Checked in cost order — two plain loads first,
        // and the key-path hash (`modifyCallbacksStore[path]`) only once this context is
        // known to hold `onModify` callbacks on a synthetic path.
        if anyModificationActiveCount == 0 && tl.postTransactions == nil {
            guard hasModifyCallbacks, modifyCallbacksStore?[path] != nil else {
                return nil
            }
        }
        var postLockCallbacks: [() -> Void] = []
        onPostTransaction(callbacks: &postLockCallbacks) { postCallbacks in
            if let callbacks = self.modifyCallbacks[path] {
                for callback in callbacks.values {
                    if let postCallback = callback(false, false) {
                        postCallbacks.append(postCallback)
                    }
                }
            }
            // Synthetic kinds (environment, preferences, …) are forwarded unless the storage key
            // was declared with `excluded: .modifications`.
            if !skipModification {
                self.didModify(callbacks: &postCallbacks, kind: kind, depth: 0, origin: self, propertyDescription: propertyDescription)
            }
        }
        return postLockCallbacks
    }

    /// Forces observation notifications for `path` without changing the stored value.
    ///
    /// Normally, writing an `Equatable` property with the same value it already holds is a no-op —
    /// no observers are notified. `touch` bypasses that optimisation: it fires all registered
    /// callbacks for the backing storage of `path` as if the value had changed, even though the
    /// value itself is unchanged.
    ///
    /// This is useful when external state that a property depends on has changed in a way that is
    /// invisible to the equality check — for example, a reference-typed backing store that is
    /// mutated in-place, or a computed property whose result depends on external state.
    ///
    /// - Parameter path: The public key path of the property whose observers should be notified.
    ///   Typically the user-visible property path (e.g. `\.document`), not the backing storage path.
    /// - Parameter modelContext: The model context used to invoke `@Observable` / TestAccess notifications.
    func touch<V>(_ path: WritableKeyPath<M, V>&Sendable, modelContext: _ModelContext<M>) {
        // Use a PathCollector as the active access so that reading via the normal _read accessor
        // triggers willAccess with the @_ModelTracked backing storage path(s).
        // This avoids any frozen-copy issues that arise when writing through a computed setter.
        let collector = PathCollector<M>()
        // model has .reference source, so reading via keyPath triggers trackedRead → PathCollector.willAccess.
        let touchTarget = model
        usingActiveAccess(collector) {
            _ = touchTarget[keyPath: path]
        }
        let backingPaths = collector.paths

        lock {
            guard !unprotectedIsDestructed else { return }
            self.didModify()
        }
        // Notify @Observable / TestAccess for each discovered backing path using the
        // type-erased invokers collected by PathCollector.
        for invoker in collector.invokers {
            invoker(modelContext)
        }
        // Fire AccessCollector onModify callbacks keyed on the backing properties.
        let postLockCallbacks: [() -> Void]? = lock {
            var callbacks: [() -> Void] = []
            for backingPath in backingPaths {
                guard let index = trackedIndex(of: backingPath) else { continue }
                onPostTransaction(callbacks: &callbacks) { postCallbacks in
                    if let cbs = self.propertyModifyCallbacks[index] {
                        for callback in cbs.values {
                            if let c = callback(false, true) { postCallbacks.append(c) }
                        }
                    }
                    if !self.isModificationExcluded(index) {
                        self.didModify(callbacks: &postCallbacks, kind: .properties, depth: 0, origin: self)
                    }
                }
            }
            return callbacks.isEmpty ? nil : callbacks
        }
        // Set forceObservation so that Observed callbacks re-emit the current value
        // even when it hasn't changed (bypassing the isSame duplicate-suppression check).
        threadLocals.withValue(true, at: \.forceObservation) {
            runPostLockCallbacks(postLockCallbacks)
        }
    }

    func transaction<T>(writeLockHolder: ModelAccess?, _ callback: () throws -> T) rethrows -> T {
        if reference.isDestructed {
            return try callback()
        }


        var postLockCallbacks: [() -> Void] = []
        defer {
            runPostLockCallbacks(postLockCallbacks)
        }

        // Lock-order inversion guard — same shape as the one in
        // `beginDirectWrite` and
        // `stateTransaction` (line ~1058). Acquire `TestAccess.lock` BEFORE
        // `context.lock` to match the reader's order.
        //
        // Without this guard, a deadlock pattern exists:
        //   Thread A: enters this `transaction`, takes `lock` (context.lock),
        //     inside `callback` does a property write which goes through
        //     `stateTransaction` and tries to take `TestAccess.lock` while
        //     still holding `context.lock` — chain `context → TestAccess`.
        //   Thread B: enters `subscript._modify` (a regular property write),
        //     takes `TestAccess.lock` then tries `context.lock` — the
        //     documented `TestAccess → context` order.
        // Cross those threads and you have the classic inversion.
        //
        // CRITICAL: `writeLockHolder` MUST be computed by the caller using
        // the SAME chain that `stateTransaction` will use inside the
        // callback — `ModelAccess.active ?? accessBox._reference?.access ??
        // ModelAccess.current`. Otherwise this method holds one `TestAccess`
        // instance's lock while the nested `stateTransaction` picks a
        // different one (when stamped access differs from `ModelAccess.current`),
        // re-introducing the same inversion via two distinct `NSRecursiveLock`s
        // — `NSRecursiveLock` allows re-entry only on identity, not "any
        // TestAccess".
        //
        // The first fix attempt (commit fa4fdea) used
        // `ModelAccess.active ?? ModelAccess.current` here, which dropped
        // the `accessBox._reference?.access` middle term and re-introduced
        // the deadlock in `testChangeOfChildConcurrency` on the very next
        // x1000 stress run. Threading the chain through the caller (which
        // has the accessBox) closes that gap.
        writeLockHolder?.acquireWriteLock()
        defer { writeLockHolder?.releaseWriteLock() }

        return try lock {
            if threadLocals.postTransactions != nil {
                return try callback()
            }

            // Assign a new unique ID to this transaction so TestAccess can coalesce
            // multiple writes to the same path into a single valueUpdates entry.
            threadLocals.currentTransactionID &+= 1
            threadLocals.postTransactions = []
            defer {
                let posts = threadLocals.postTransactions!
                threadLocals.postTransactions = nil
                threadLocals.observersCollectedAtTransactionEnd = []
                for postTransaction in posts {
                    postTransaction(&postLockCallbacks)
                }
                threadLocals.observersCollectedAtTransactionEnd = nil
            }

            return try callback()
        }
    }

    /// Defers context creation for a child: stores a factory on its Reference and skips
    /// the `Context.init` + lock work until the child is first accessed.
    ///
    /// NOTE: We intentionally do NOT mark anything as seen here. Removal detection only
    /// concerns children that have a live context (tracked in `children` dict); lazy children
    /// with no context have nothing to tear down and are simply not re-registered if they
    /// disappear from the array.
    func registerLazyChild<C: ModelContainer, Child: Model>(containerPath: WritableKeyPath<M, C>, elementPath: WritableKeyPath<C, Child>, childModel: Child) {
        // Weak self to avoid a retain cycle: the factory closure is stored on the child's
        // Reference which may outlive this parent context.
        childModel.modelContext._source.reference.setLazyContextCreator { [weak self] in
            // Re-entrance guard: context may have been created by a concurrent materialize call.
            if let existing = childModel.modelContext._source.reference.context { return existing }
            // Parent context is gone; cannot create child context.
            guard let self else { return nil }
            return self.childContext(containerPath: containerPath, elementPath: elementPath, childModel: childModel)
        }
    }

    func childContext<C: ModelContainer, Child: Model>(containerPath: WritableKeyPath<M, C>, elementPath: WritableKeyPath<C, Child>, childModel: Child) -> Context<Child> {
        var postLockCallbacks: [() -> Void] = []
        defer {
            runPostLockCallbacks(postLockCallbacks)
        }
        return lock {
            let modelRef = ModelRef(elementPath: elementPath, id: childModel.id)

            if let child = children[containerPath]?[modelRef] as? Context<Child> {
                seenChildren.insert(child.referenceIdentity)
                return child
            }

            assert(children[containerPath]?[modelRef] == nil)

            if let child = childModel.modelContext.context {
                if storesAsReferenceLocked(child, at: containerPath, as: modelRef, callbacks: &postLockCallbacks) {
                    return child
                }
                auditStoredLiveChild(child, at: containerPath, as: modelRef, callbacks: &postLockCallbacks)
                child.addParent(self, callbacks: &postLockCallbacks)
                children[containerPath, default: [:]][modelRef] = child
                // Only update myModelRef for same-hierarchy children (child.lock === self.lock).
                // Cross-hierarchy children (e.g. re-anchoring into a different test's hierarchy)
                // must not have their myModelRef overwritten under a foreign lock, as that would
                // race with childFastPathLocked reading myModelRef under the child's own lock.
                if child.lock === self.lock {
                    child.myModelRef = modelRef
                }
                didRegisterLocked(child, at: containerPath)
                return child
            } else {
                // Ensure that DependencyValues._current reflects this context's own captured
                // DependencyValues before creating the child context. Context.init calls
                // Use withOwnDependencies (not withDependencies(from: self)) to ensure the
                // child context captures this context's exact DependencyValues without merging
                // with the caller's task-local. withDependencies(from:) does:
                //   self.deps.merging(DependencyValues._current)  ← _current wins
                // so if a background task launched from an *ancestor* context is executing here,
                // its task-local would overwrite this context's dep overrides. By unconditionally
                // replacing _current with self's deps, the child correctly inherits this context.
                let child = withOwnDependencies {
                    Context<Child>(model: childModel, lock: lock, dependencies: nil, parent: self)
                }
                children[containerPath, default: [:]][modelRef] = child
                child.myModelRef = modelRef
                didRegisterLocked(child, at: containerPath)
                return child
            }
        }
    }

    // MARK: - MutableCollection variants (no ModelContainer constraint)
    //
    // These mirror the existing ModelContainer-constrained overloads but work with any
    // MutableCollection whose elements are Model & Identifiable. ModelRef uses the element's
    // Identifiable `id` as the registry key — the outer `containerPath` dict key already
    // distinguishes collections, so `id` alone disambiguates elements within a bucket.
    //
    // NOTE on `id`: this is the element's *Identifiable* `id`, NOT necessarily the per-instance
    // `modelID`. For a default-`id` @Model the two coincide; a @Model that declares an explicit
    // `id` shadows the default, so the key is that domain id. This is deliberate: `id` is the
    // stable-identity slot key (the ForEach / IdentifiedArray model), so replacing an element with
    // a NEW instance carrying an existing `id` CONTINUES the live child — its context, activation,
    // tasks and state are preserved and the new instance's birth state is intentionally ignored
    // (to change a child, mutate it; do not replace it). The required contract is the standard
    // Identifiable one: `id` must be UNIQUE WITHIN THIS COLLECTION at any instant — two distinct
    // instances sharing an `id` in one collection are conflated onto a single context. See
    // ExplicitIdReplacementTests for the full characterization.

    /// Creates or retrieves the child context for a `MutableCollection` element,
    /// using `ModelRef(id: childModel.id)` as the registry key.
    func childContextForCollection<C: MutableCollection, Child: Model>(
        containerPath: WritableKeyPath<M, C>,
        childModel: Child
    ) -> Context<Child> where C.Element == Child {
        let elementPath = \C.self
        var postLockCallbacks: [() -> Void] = []
        defer { runPostLockCallbacks(postLockCallbacks) }
        return lock {
            let modelRef = ModelRef(elementPath: elementPath, id: childModel.id)

            if let child = children[containerPath]?[modelRef] as? Context<Child> {
                seenChildren.insert(child.referenceIdentity)
                return child
            }

            assert(children[containerPath]?[modelRef] == nil)

            if let child = childModel.modelContext.context {
                if storesAsReferenceLocked(child, at: containerPath, as: modelRef, callbacks: &postLockCallbacks) {
                    return child
                }
                auditStoredLiveChild(child, at: containerPath, as: modelRef, callbacks: &postLockCallbacks)
                child.addParent(self, callbacks: &postLockCallbacks)
                children[containerPath, default: [:]][modelRef] = child
                if child.lock === self.lock {
                    child.myModelRef = modelRef
                }
                didRegisterLocked(child, at: containerPath)
                return child
            } else {
                let child = withOwnDependencies {
                    Context<Child>(model: childModel, lock: lock, dependencies: nil, parent: self)
                }
                children[containerPath, default: [:]][modelRef] = child
                child.myModelRef = modelRef
                didRegisterLocked(child, at: containerPath)
                return child
            }
        }
    }

    /// Defers context creation for a `MutableCollection` child element.
    func registerLazyChildForCollection<C: MutableCollection, Child: Model>(
        containerPath: WritableKeyPath<M, C>,
        childModel: Child
    ) where C.Element == Child {
        childModel.modelContext._source.reference.setLazyContextCreator { [weak self] in
            if let existing = childModel.modelContext._source.reference.context { return existing }
            guard let self else { return nil }
            return self.childContextForCollection(containerPath: containerPath, childModel: childModel)
        }
    }

    /// Reconciles the child contexts of a `MutableCollection` property that does not conform
    /// to `ModelContainer` against `collection`, the value being written. Mirrors
    /// `updateContext(for:at:)` using cursor-free index-based traversal.
    ///
    /// Elements whose context is current take the fast path (`childFastPathLocked`) and are
    /// otherwise untouched; the rest are registered (`childContextForCollection`) and appended
    /// to `changed`. Those are the only elements whose subtree can hold a not-yet-activated
    /// context — every path that creates a context activates it before the write returns (the
    /// single-child write, this one, `materializeLazyContext`, the anchor), and
    /// `Context.onActivate` recurses through registered children — so the caller activates
    /// exactly them rather than walking every element's value tree (see `_performCollectionSet`).
    ///
    /// Returns the registered children the new value no longer contains, and whether the id
    /// sequence is unchanged relative to `old` — the same positional `.id` comparison
    /// `collectionIsSame` makes, folded into this pass so a write walks the collection once
    /// instead of three times and never boxes an element as `Any`.
    ///
    /// **Must be called with the hierarchy lock held** — same contract as `updateContext`.
    func updateContextForCollection<C: MutableCollection>(
        for collection: inout C,
        old: C,
        at path: WritableKeyPath<M, C>,
        changed: inout [C.Element]
    ) -> (removed: [AnyContext], sameStructure: Bool) where C.Element: Model & Identifiable & Sendable, C.Index: Sendable, C.Element.ID: Sendable {
        var sameStructure = old.count == collection.count
        var oldIterator = old.makeIterator()
        guard !isDestructed else {
            if sameStructure {
                sameStructure = zip(collection, old).allSatisfy { $0.id == $1.id }
            }
            return ([], sameStructure)
        }

        seenChildren.removeAll(keepingCapacity: true)
        return withReconcileBucket(for: path) {
            // Registered once every element is checked: see `checkingNewValue`.
            var toRegister: [C.Index] = []
            var isRejected = false
            var index = collection.startIndex
            let end = collection.endIndex
            while index != end {
                let element = collection[index]
                if sameStructure {
                    if let previous = oldIterator.next(), previous.id == element.id {} else {
                        sameStructure = false
                    }
                }

                switch childFastPathLocked(element, at: path, liveIsStale: false) {
                case .upToDate, .lazyPending:
                    break
                case .destructedOrFrozen:
                    isRejected = true
                case .needsRegistration:
                    toRegister.append(index)
                    if holdsRemovedModel(element) { isRejected = true }
                }
                collection.formIndex(after: &index)
            }
            if isRejected {
                threadLocals.didReplaceModelWithDestructedOrFrozenCopy = true
                return ([], sameStructure)
            }

            for index in toRegister {
                let element = collection[index]
                // Checked again: an earlier element may be the same model.
                switch childFastPathLocked(element, at: path, liveIsStale: false) {
                case .upToDate, .lazyPending:
                    break
                case .destructedOrFrozen:
                    threadLocals.didReplaceModelWithDestructedOrFrozenCopy = true
                case .needsRegistration:
                    // Create or update the child context. A fresh instance reusing a registered
                    // `.id` continues that child: it is re-pointed at the existing context.
                    let childContext = childContextForCollection(containerPath: path, childModel: element)
                    if childContext !== element.modelContext.context {
                        var registered = element
                        registered.withContextAdded(context: childContext, containerPath: \.self, elementPath: \.self, includeSelf: false, hierarchyLockHeld: true)
                        registered.modelContext = _ModelContext(context: childContext)
                        collection[index] = registered
                        changed.append(registered)
                    } else {
                        changed.append(element)
                    }
                }
            }
            return (unseenChildren(at: path), sameStructure)
        }
    }

    // MARK: - ContainerCollection variants (MutableCollection<ModelContainer & Identifiable>)
    //
    // These handle MutableCollection properties whose element type is `ModelContainer & Identifiable`
    // but the collection itself is NOT ModelContainer (e.g. IdentifiedArray<@ModelContainer enum>).
    // The inner child Model's context is stored under `children[collectionPath]` using
    // `ModelRef(id: childModel.id)` (the inner Model's Identifiable id) as the registry key, with a
    // constant `elementPath`, so no per-element cursor key path is needed — eliminating the 3 heap
    // allocations that cursor construction would otherwise require before every registry lookup.
    // As with `childContextForCollection`, `id` is the Identifiable id (== modelID only for a
    // default-`id` @Model); see the stable-identity contract note there.

    /// Creates or retrieves the child context for a `Model` child inside a `ModelContainer`
    /// element of a `MutableCollection` that is not itself `ModelContainer`.
    ///
    /// Uses `ModelRef(id: childModel.id)` as the registry key with a constant `elementPath`, so no
    /// cursor key path is needed to disambiguate elements. This eliminates the 3 cursor allocations
    /// that would otherwise be required before every registry lookup. `id` is the element's
    /// Identifiable id — see the stable-identity contract note above `childContextForCollection`.
    func childContextForContainerCollectionModel<C: MutableCollection, Child: Model>(
        collectionPath: WritableKeyPath<M, C>,
        childModel: Child
    ) -> Context<Child> where C.Element: ModelContainer & Identifiable & Sendable {
        var postLockCallbacks: [() -> Void] = []
        defer { runPostLockCallbacks(postLockCallbacks) }
        return lock {
            let modelRef = ModelRef(elementPath: \C.self, id: childModel.id)

            if let child = children[collectionPath]?[modelRef] as? Context<Child> {
                seenChildren.insert(child.referenceIdentity)
                return child
            }

            assert(children[collectionPath]?[modelRef] == nil)

            if let child = childModel.modelContext.context {
                if storesAsReferenceLocked(child, at: collectionPath, as: modelRef, callbacks: &postLockCallbacks) {
                    return child
                }
                auditStoredLiveChild(child, at: collectionPath, as: modelRef, callbacks: &postLockCallbacks)
                child.addParent(self, callbacks: &postLockCallbacks)
                children[collectionPath, default: [:]][modelRef] = child
                if child.lock === self.lock {
                    child.myModelRef = modelRef
                }
                didRegisterLocked(child, at: collectionPath)
                return child
            } else {
                let child = withOwnDependencies {
                    Context<Child>(model: childModel, lock: lock, dependencies: nil, parent: self)
                }
                children[collectionPath, default: [:]][modelRef] = child
                child.myModelRef = modelRef
                didRegisterLocked(child, at: collectionPath)
                return child
            }
        }
    }

    /// Reconciles the `Model` children of the `ModelContainer` elements of a `MutableCollection`
    /// property that does not conform to `ModelContainer`. Mirrors `updateContextForCollection`
    /// (same `old` / `changed` / return contract) but traverses each element's model children
    /// with `AnchorVisitorForContainerElement`; an element is written back only when the
    /// traversal changed it, and appended to `changed` only when it registered something.
    ///
    /// **Must be called with the hierarchy lock held** — same contract as `updateContext`.
    func updateContextForContainerCollection<C: MutableCollection>(
        for collection: inout C,
        old: C,
        at path: WritableKeyPath<M, C>,
        changed: inout [C.Element]
    ) -> (removed: [AnyContext], sameStructure: Bool)
        where C.Element: ModelContainer & Identifiable & Sendable, C: Sendable, C.Index: Sendable, C.Element.ID: Sendable {
        var sameStructure = old.count == collection.count
        var oldIterator = old.makeIterator()
        guard !isDestructed else {
            if sameStructure {
                sameStructure = zip(collection, old).allSatisfy { $0.id == $1.id }
            }
            return ([], sameStructure)
        }

        seenChildren.removeAll(keepingCapacity: true)
        return withReconcileBucket(for: path) {
            // Registered once every element is checked: see `checkingNewValue`.
            var toRegister: [C.Index] = []
            let isRejected = checkingNewValue {
                var index = collection.startIndex
                let end = collection.endIndex
                while index != end {
                    let element = collection[index]
                    if sameStructure {
                        if let previous = oldIterator.next(), previous.id == element.id {} else {
                            sameStructure = false
                        }
                    }
                    var visitor = AnchorVisitorForContainerElement(
                        value: element,
                        context: self,
                        collectionPath: path,
                        elementID: threadLocals.withForceDirectAccess { element.id },
                        capturedElement: element,
                        hierarchyLockHeld: true
                    )
                    foundNewModel = false
                    element.visit(with: &visitor, includeSelf: false)
                    if foundNewModel { toRegister.append(index) }
                    collection.formIndex(after: &index)
                }
            }
            if isRejected { return ([], sameStructure) }

            for index in toRegister {
                let element = collection[index]
                let id = threadLocals.withForceDirectAccess { element.id }

                var elementVisitor = AnchorVisitorForContainerElement(
                    value: element,
                    context: self,
                    collectionPath: path,
                    elementID: id,
                    capturedElement: element,
                    hierarchyLockHeld: true
                )
                element.visit(with: &elementVisitor, includeSelf: false)
                if elementVisitor.didChange {
                    collection[index] = elementVisitor.value
                }
                if elementVisitor.didRegister {
                    changed.append(elementVisitor.value)
                }
            }
            return (unseenChildren(at: path), sameStructure)
        }
    }
}

extension Context {
    /// Backing storage for one live model or one snapshot copy.
    ///
    /// ## Lifecycle (live reference)
    /// 1. **Pre-anchor**: created by `@_ModelTracked` init accessor. `state` is set; `_context`
    ///    is nil; `_isDestructed` is false.
    /// 2. **Anchored**: `_context` is set by `Context.init`. All pre-anchor copies holding this
    ///    Reference automatically see the context. `state` is the live mutable state, mutated
    ///    under the context lock.
    /// 3. **Destructed**: `destruct()` sets `_isDestructed = true`. `state` is NOT cleared —
    ///    it retains the last-seen values so SwiftUI can still read them during the TTL window.
    ///    `clearStateForGeneration` (from Context.deinit) nils `_context` once the last context
    ///    deinits, but does NOT clear `state`.
    /// 4. **Cleared**: `clear()` zeroes `state` after the last-seen TTL expires to break any
    ///    retain cycles (closures in `_State` may capture models holding this Reference).
    ///    Sets `_stateCleared = true`.
    ///
    /// ## Snapshot reference (`_snapshotLifetime != nil`)
    /// Created independently via `init(modelID:state:lifetime:)`. `_context` is always nil;
    /// `state` is immutable (writes are guarded at the source level); `_isDestructed` is false.
    ///
    /// ## Single Reference per model lifetime
    /// All copies of a model (pending and live) share the same Reference from creation.
    /// When `Context.init` calls `setContext`, all those copies immediately see the context
    /// via `ref._context` — no forwarding indirection needed.
    ///
    /// ## Exclusivity checking
    /// The stored fields the read path touches are `@exclusivity(unchecked)`. Every access
    /// to them is a plain get or set under a lock (this Reference's own, the hierarchy
    /// lock, or both) — never a `_modify`/`inout` access that stays open while other code
    /// runs — so no two accesses to one of them can ever overlap on a thread, and the
    /// dynamic `swift_beginAccess`/`swift_endAccess` pair the compiler would otherwise emit
    /// per access could only ever confirm that. (Cross-thread conflicts are not what the
    /// dynamic check detects in the first place; those are the locks' job.) `state` itself
    /// is deliberately NOT unchecked: its `_modify` yields the stored value in place, and
    /// the borrow lifetime discipline documented at `Context.trackedRead` relies on the
    /// checker.
    @usableFromInline
    final class Reference: @unchecked Sendable {
        let modelID: ModelID
        private let lock = LockOrder.makeLock(.reference)
        @exclusivity(unchecked) private weak var _context: Context<M>?
        /// Strong reference to the live context's hierarchy lock, maintained in exact
        /// lockstep with `_context` (set in `setContext`, cleared in
        /// `clearStateForGeneration` — the only two sites that touch `_context`).
        ///
        /// `_context` has to stay `weak`: the Context holds this Reference strongly, so a
        /// strong back-reference would be a retain cycle and no Context would ever deinit.
        /// The hierarchy lock is a *leaf* object though — an `NSRecursiveLock` references
        /// nothing — so holding it strongly is cycle-free while giving
        /// `withHierarchyLockIfLive` the one thing it actually needs. That skips the weak
        /// load (side-table traffic, ~40 ns measured in Release) on every read that routes
        /// through the `dynamicMember` getter, which is the O(N) per-element cost during
        /// collection reconciliation.
        ///
        /// Non-nil exactly when `_context` is non-nil, so `withHierarchyLockIfLive` locks
        /// under precisely the same condition as before.
        @exclusivity(unchecked) private var _hierarchyLock: NSRecursiveLock?
        @exclusivity(unchecked) private var _isDestructed = false
        /// The parent this model was removed from, held weakly. A removed model stays
        /// readable: its ancestor walks continue from that parent while it is alive, so a read that races its removal (a memoize recompute iterating a list
        /// that still holds it, a SwiftUI body, teardown work) finds the real ancestors
        /// rather than none. Lives here rather than on the Context because the Context
        /// deinits shortly after removal while the model value can outlive it. Weak, so
        /// it never extends a parent's lifetime. Reset when the model is anchored again.
        private var _lastParent: AnyContext.WeakParent?
        /// The dependencies this model resolved against when it was removed, so a removed
        /// model reads the values its tree used (test overrides included) instead of the
        /// default ones. Released together with the last-seen state in `clear(ifGeneration:)`:
        /// a dependency value could capture the model and keep it alive.
        private var _lastDependencies: DependencyValues?
        /// Whether the context removed last was a dependency context (see `isRemoved`).
        @exclusivity(unchecked) private var _wasDependency = false
        /// Monotonically-increasing generation counter. Incremented each time `setContext` runs
        /// (including re-anchoring). `Context` stores its own generation so `deinit` can call
        /// `clearStateForGeneration` without affecting state claimed by a newer Context.
        private var _generation: Int = 0
        /// The current anchoring generation (see `clear(ifGeneration:)`).
        var generation: Int { lock { _generation } }
        /// Number of live Context instances that have claimed this Reference (called `setContext`
        /// but not yet called `clearStateForGeneration`). `_context` is only nilled when this
        /// count drops to zero — prevents concurrent tests sharing a static `let testValue`
        /// Reference from clearing each other's live state.
        private var _liveContextCount: Int = 0
        /// Set by `reserveOrFork()` before Context.init to pre-increment `_liveContextCount`.
        /// Consumed (cleared) by the next `setContext(_:)` call.
        private var _isReserved: Bool = false
        /// Lazy context factory, set by `registerLazyChild` for collection elements.
        /// Cleared (set to nil) after first use in `materializeLazyContext()`.
        /// Returns nil if the parent context was deallocated before the child was materialized.
        private var _lazyContextCreator: (() -> Context<M>?)?
        /// Backing storage for `state`. Allocated once per Reference and initialised either in
        /// `init` (an explicit state, or a construction frame that is already complete) or by
        /// `_materializeState()` once the last required property has been assigned.
        ///
        /// A raw pointer rather than an `Optional` so the `state` accessors can yield the value
        /// *in place* (`pointee` is an addressor): every keypath projection on the read path
        /// borrows the struct without copying it, exactly as the former stored property did.
        /// `Optional` storage would turn each `state[keyPath:]` into a whole-struct copy.
        private let _stateStorage: UnsafeMutablePointer<M._ModelState> = .allocate(capacity: 1)
        /// True once `_stateStorage` holds a fully built value. False only while a user-written
        /// `init` body is still assigning properties that have no default value (see `_pending`).
        ///
        /// Read without the lock on the hot path. That is sound because the flag flips exactly
        /// once, under the lock, and — in every well-formed flow — *inside* the constructing
        /// `init` body: the last required assignment materialises synchronously, before the
        /// model value can escape to another thread. A Reference that never materialises (an
        /// init that skipped a required property) traps on first whole-state use regardless
        /// of which thread gets there first.
        @exclusivity(unchecked) private(set) var _hasMaterializedState: Bool
        /// The construction frame, kept until every required property has been assigned.
        /// Properties are read and written through it in the meantime (`_readPending`,
        /// `_pendingBox`, `_writeDirect`). Nil once materialised.
        private var _pending: PendingStorage<M._ModelState>?
        /// The macro-generated `_makeState`: builds `_State` from `_pending`, or returns nil
        /// (recording the missing key path on the frame) while a required property is unassigned.
        private var _factory: ((PendingStorage<M._ModelState>) -> M._ModelState?)?

        /// Live, last-seen (removed) or snapshot state. After `clear()`, replaced with genesis state to release
        /// live-model references.
        ///
        /// Whole-state access on an unmaterialised Reference materialises it first, trapping
        /// with the property name if a required property was never assigned — the model is
        /// being anchored, copied, or read as a whole before its `init` finished the job.
        @usableFromInline var state: M._ModelState {
            _read {
                if !_hasMaterializedState { _materializeState() }
                yield _stateStorage.pointee
            }
            set {
                if _hasMaterializedState {
                    _stateStorage.pointee = newValue
                } else {
                    _adoptState(newValue)
                }
            }
            _modify {
                if !_hasMaterializedState { _materializeState() }
                yield &_stateStorage.pointee
            }
        }
        /// True after `clear()`. Reads from a cleared reference will reportIssue and
        /// return a genesis fallback.
        @exclusivity(unchecked) @usableFromInline var _stateCleared: Bool = false
        /// Set by `clear` when the release came from `lastSeenTimeToLive` (an app, not a
        /// test scope's end): when the model was removed, in `LastSeenReleaseQueue`'s clock.
        /// A read after that reset gets the initial state, not the last one, and is reported
        /// (`reportReadAfterReset`). Guarded by `lock`, like `_stateCleared`.
        @exclusivity(unchecked) var _resetAfterTimeToLive: UInt64?
        /// Genesis state captured at the first `setContext` call (post-`withContextAdded`).
        /// All property values are correct at that point (no self-referencing closures yet).
        /// Used to restore `state` when re-anchoring a static dependency model, and as a
        /// safe fallback for reads on a cleared reference. Falls back to `state` until
        /// captured (never read before `_hasGenesis = true` in practice).
        private var _genesisStorage: M._ModelState?
        @usableFromInline var _genesisState: M._ModelState {
            get { _genesisStorage ?? state }
            set { _genesisStorage = newValue }
        }
        /// True once genesis has been captured (set in `setContext` on first anchor).
        @exclusivity(unchecked) @usableFromInline var _hasGenesis: Bool = false
        /// Incremented by `_ModelSourceBox.subscript[write:access:]._modify` whenever a tracked
        /// property is mutated on a pre-anchor Reference. Used by `Context.init` to detect whether
        /// a stored child's dep closure performed a read-modify-write on a dep model inherited from
        /// the parent's `capturedDependencies` — even when Swift's compound-access optimization
        /// bypasses the outer `ModelDependencies.subscript` write-back.
        var _stateVersion: Int = 0
        /// Non-nil only for snapshot references (frozen copies). Immutable after init.
        private let _snapshotLifetime: ModelLifetime?
        /// True when this Reference backs a snapshot (a frozen copy) rather than a live model.
        var isSnapshot: Bool { _snapshotLifetime != nil }

        /// True when a lazy context factory is pending (not yet materialized).
        var hasLazyContextCreator: Bool {
            lock { _lazyContextCreator != nil }
        }

        /// This model's position in the `children` bucket of the parent that last registered
        /// it — the reconcile registration record. `Context.childFastPathLocked` checks the
        /// entry at this position for identity instead of hashing a `ModelRef`, and without
        /// loading the (weak) context at all; a stale or foreign value only costs the hashed
        /// fallback, which refreshes it. Written under this lock by the registering parent
        /// (`setRegisteredPosition`; same-hierarchy parents only, like `myModelRef`) and by
        /// `removeChild` when entries after a removed one shift; read by `reconcileSnapshot`.
        private var _registeredPosition = -1

        func setRegisteredPosition(_ position: Int) {
            lock.lock()
            _registeredPosition = position
            lock.unlock()
        }

        /// What `Context.childFastPathLocked` reads to classify a collection element.
        struct ReconcileSnapshot {
            let isDestructed: Bool
            let hasLazyContextCreator: Bool
            let snapshotLifetime: ModelLifetime?
            /// The live context's hierarchy lock — non-nil exactly when a context is live.
            let hierarchyLock: NSRecursiveLock?
            let registeredPosition: Int
        }

        /// One locked read of everything `Context.childFastPathLocked` needs to classify a
        /// collection element — the pieces `lifetime`, `hasLazyContextCreator` and `context`
        /// each take this lock for separately, two of them loading the weak `_context`.
        /// Deliberately does NOT load `_context`: a positional identity match against the
        /// parent's bucket (`_registeredPosition`) proves registration without it.
        func reconcileSnapshot() -> ReconcileSnapshot {
            lock.lock()
            defer { lock.unlock() }
            return ReconcileSnapshot(
                isDestructed: _isDestructed,
                hasLazyContextCreator: _lazyContextCreator != nil,
                snapshotLifetime: _snapshotLifetime,
                hierarchyLock: _hierarchyLock,
                registeredPosition: _registeredPosition
            )
        }

        /// Registers a factory that creates this Reference's context on demand.
        /// Called by `Context.registerLazyChild` for collection element children.
        func setLazyContextCreator(_ creator: @escaping () -> Context<M>?) {
            lock { _lazyContextCreator = creator }
        }

        /// Creates the context on demand if a lazy factory was registered.
        ///
        /// Lock ordering: grab+clear factory under Reference lock, release, then call factory
        /// (which acquires tree lock → setContext re-acquires Reference lock re-entrantly).
        /// This avoids holding both locks simultaneously.
        func materializeLazyContext() -> Context<M>? {
            // Fast path: context already exists.
            if let ctx = lock({ _context }) { return ctx }

            // Grab and clear the factory under the Reference lock, then release before calling it.
            let factory: (() -> Context<M>?)? = lock {
                let f = _lazyContextCreator
                _lazyContextCreator = nil
                return f
            }

            guard let factory, let ctx = factory() else { return nil }

            _ = ctx.onActivate()
            return ctx
        }

        /// Creates a live Reference with initial state.
        init(modelID: ModelID, state: M._ModelState) {
            self.modelID = modelID
            _stateStorage.initialize(to: state)
            _hasMaterializedState = true
            self._snapshotLifetime = nil
            self._frozenBuildKey = 0
        }

        /// Creates a live Reference from a construction frame. Builds `state` immediately when
        /// the frame is complete (memberwise init, or a user-written init whose every tracked
        /// property has a default); otherwise keeps the frame and lets the init body's
        /// assignments complete it — see `_writeDirect`. No placeholder value is ever
        /// fabricated for an unassigned property: there is no bit pattern that is valid for
        /// every type (an all-zero existential, for one, crashes on its first copy).
        init(modelID: ModelID, pending: PendingStorage<M._ModelState>, factory: @escaping (PendingStorage<M._ModelState>) -> M._ModelState?) {
            self.modelID = modelID
            self._snapshotLifetime = nil
            self._frozenBuildKey = 0
            if let built = factory(pending) {
                _stateStorage.initialize(to: built)
                _hasMaterializedState = true
            } else {
                _hasMaterializedState = false
                _pending = pending
                _factory = factory
            }
        }

        /// Creates a snapshot Reference (a frozen copy) with independent state. `buildKey`
        /// is the frozen copy's build (`threadLocals.frozenBuildKey`): see
        /// `acceptsSnapshotWrite`.
        init(modelID: ModelID, state: M._ModelState, lifetime: ModelLifetime, buildKey: UInt64 = 0) {
            self.modelID = modelID
            _stateStorage.initialize(to: state)
            _hasMaterializedState = true
            self._snapshotLifetime = lifetime
            self._frozenBuildKey = buildKey
        }

        /// The build this frozen copy came from (`FrozenBuildKey`), 0 when it isn't one.
        let _frozenBuildKey: UInt64

        /// Whether a write to this snapshot is applied. A frozen copy is immutable once
        /// built: only its own build writes to it, filling in its frozen children. The one
        /// exception is `TestAccess`'s record of the last state (`mirrorCopy`), which it
        /// keeps up to date in place and never hands out.
        var acceptsSnapshotWrite: Bool {
            guard _snapshotLifetime == .frozenCopy, threadLocals.isApplyingSnapshot else { return false }
            return _frozenBuildKey == FrozenBuildKey.mirror || _frozenBuildKey == threadLocals.frozenBuildKey
        }

        deinit {
            if _hasMaterializedState {
                _stateStorage.deinitialize(count: 1)
            }
            _stateStorage.deallocate()
        }

        // MARK: Construction frame (pre-materialisation)

        /// Installs a fully built state. Must be called with the lock held or from `init`.
        private func _installState(_ built: M._ModelState) {
            _stateStorage.initialize(to: built)
            _hasMaterializedState = true
            _pending = nil
            _factory = nil
        }

        /// Whole-state assignment on an unmaterialised Reference: the value *is* the state.
        private func _adoptState(_ built: M._ModelState) {
            lock.lock()
            defer { lock.unlock() }
            if _hasMaterializedState {
                _stateStorage.pointee = built
            } else {
                _installState(built)
            }
        }

        /// Builds `state` from the construction frame. Reached by any whole-state access
        /// (anchoring, `frozenCopy`, `_modelState`, a keypath projection through `state`)
        /// that arrives before the init body has assigned every required property — which
        /// means the model escaped its `init` incomplete, so this traps naming the property.
        private func _materializeState() {
            lock.lock()
            defer { lock.unlock() }
            guard !_hasMaterializedState else { return }
            guard let pending = _pending, let factory = _factory else {
                preconditionFailure("SwiftModel: Reference has neither state nor a construction frame — this is a bug in SwiftModel.")
            }
            guard let built = factory(pending) else {
                fatalError(pending.neverAssignedMessage(modelType: M.self))
            }
            _installState(built)
        }

        /// Reads `path` from the construction frame (or from `state` once materialised).
        /// Traps naming the property if it has not been assigned yet — reading a property
        /// in an init body before assigning it.
        func _readPending<T>(_ path: WritableKeyPath<M._ModelState, T>) -> T {
            lock.lock()
            defer { lock.unlock() }
            if _hasMaterializedState {
                return _stateStorage.pointee[keyPath: path]
            }
            guard let pending = _pending else {
                preconditionFailure("SwiftModel: Reference has neither state nor a construction frame — this is a bug in SwiftModel.")
            }
            return pending.value(for: path, modelType: M.self)
        }

        /// The frame's box for `path`, so an in-place mutation (`_modify`) in an init body can
        /// yield straight into the frame. Traps naming the property if it has not been assigned.
        func _pendingBox<T>(_ path: WritableKeyPath<M._ModelState, T>) -> TypedPendingValue<T> {
            lock.lock()
            defer { lock.unlock() }
            guard let pending = _pending, let box = pending.box(for: path) else {
                fatalError(PendingStorage<M._ModelState>.neverAssignedMessage(for: path, modelType: M.self))
            }
            return box
        }

        /// Pre-anchor write. Into `state` when materialised; otherwise into the construction
        /// frame — and, if that assignment completed the frame, materialises `state` right
        /// here, synchronously, inside the init body that made it.
        func _writeDirect<T>(_ path: WritableKeyPath<M._ModelState, T>, _ value: T) {
            lock.lock()
            defer { lock.unlock() }
            if _hasMaterializedState {
                _stateStorage.pointee[keyPath: path] = value
                return
            }
            guard let pending = _pending, let factory = _factory else {
                preconditionFailure("SwiftModel: Reference has neither state nor a construction frame — this is a bug in SwiftModel.")
            }
            pending.store(path, value)
            if let built = factory(pending) {
                _installState(built)
            }
        }

        var lifetime: ModelLifetime {
            if let _snapshotLifetime { return _snapshotLifetime }
            return context?.lifetime ?? lock {
                _isDestructed ? .destructed : .initial
            }
        }

        @usableFromInline
        var context: Context<M>? {
            // Explicit lock()/unlock() rather than `lock { _context }`: the latter routes
            // through `NSLocking.callAsFunction` → Foundation's non-inlinable generic
            // `withLock<R>`, adding a call plus a reabstraction thunk to what is the
            // single hottest resolution on every read path.
            lock.lock()
            defer { lock.unlock() }
            return _context
        }

        /// The write path's `context`: the live context, plus `isRemoved` (see below) for a
        /// model removed from its tree, whose context may still be finishing the teardown.
        /// One lock window, the one `context` already takes.
        var writeTarget: (context: Context<M>?, isRemoved: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (_context, _isDestructed && !_wasDependency)
        }

        /// True for a model removed from its tree: writes to it have no effect. Not for a
        /// dependency model, which a later test re-anchors (`static let testValue`) and
        /// whose dependency setup writes to it before that. A model that was never
        /// anchored skips the lock (`_hasGenesis` is set once, at first anchoring).
        var isRemoved: Bool {
            guard _hasGenesis else { return false }
            return lock { _isDestructed && !_wasDependency }
        }

        /// The live context together with its registrar identity token for the tracked
        /// property at `index` (nil token when the tree has no registrar), or nil when no
        /// context is live — the tracked read's replacement for `context`. Both are
        /// resolved in the ONE `lock` window the read already pays to load `_context`, so
        /// the token costs no extra acquisition, and it is in hand before the hierarchy
        /// lock is taken: `Context.trackedRead` must register the access before it reads
        /// the value (see its doc comment). This lock guards `Context._observerTokens`.
        @usableFromInline
        func liveContextAndObserverToken(_ index: Int) -> (Context<M>, AnyObject?)? {
            lock.lock()
            defer { lock.unlock() }
            guard let context = _context else { return nil }
            let token: AnyObject? = context.useObservationRegistrar ? context._observerTokenUnderReferenceLock(index) : nil
            return (context, token)
        }

        /// The cached registrar key path of `context` (a context of this Reference) for a
        /// synthetic observation path, built with `make` on first use. Takes `lock`, a leaf
        /// lock: callers may hold the hierarchy lock or none.
        func syntheticObserverToken(of context: Context<M>, _ slot: _SyntheticObserverSlot?, make: () -> AnyObject) -> AnyObject {
            lock.lock()
            defer { lock.unlock() }
            return context._syntheticObserverTokenUnderReferenceLock(slot, make: make)
        }

        /// The registrar identity token of `context` (which must be a context of this
        /// Reference) for the property at `index`, for the write side. Takes `lock`; the
        /// caller holds the hierarchy lock, which is the established order.
        func observerToken(of context: Context<M>, _ index: Int) -> AnyObject {
            lock.lock()
            defer { lock.unlock() }
            return context._observerTokenUnderReferenceLock(index)
        }

        /// The `withUntrackedModelReads` read of `statePath` on a live model, or `nil` when
        /// no context is live (the caller then falls back to the pre-anchor / snapshot
        /// `dynamicMember` read, exactly as it did when `context` resolved to nil).
        ///
        /// An untracked read needs nothing from the `Context` object itself: only the
        /// hierarchy lock to project `state` under, and whether the model is destructed
        /// (which decides the transition-override / cleared-state handling — the same
        /// branches as `Context.trackedRead`). Both live on this Reference, so the read
        /// never loads the weak `_context`. That removes `swift_weakLoadStrong` plus the
        /// strong retain/release it hands back — ~15% of an untracked read in the
        /// 8-thread contention profile — while the locking discipline is unchanged:
        /// Reference lock to resolve `_hierarchyLock` / `_isDestructed` (both written
        /// under it — `setContext`, `clearStateForGeneration`, `destruct`), released
        /// before the hierarchy lock is taken (AnyContext.lock → Reference.lock order is
        /// never held across), then the projection under the hierarchy lock, like every
        /// other `state` read.
        ///
        /// `_isDestructed` stands in for `Context.unprotectedIsDestructed` here. Both are
        /// flipped by the same `onRemoval` pass (`modeLifeTime = .destructed` in
        /// `AnyContext.onRemoval`, then `reference.destruct(…)` in `Context.onRemoval`), and
        /// the only thing the flag gates besides the override is the "cleared with no
        /// genesis" report, which needs `_stateCleared` — set by `clear`, which runs from a
        /// deferred callback long after both flags are up. `_hierarchyLock` is non-nil
        /// exactly when `_context` is (see its doc comment), so "live" is the same
        /// condition the tracked path tests; the one difference is a Context mid-`deinit`
        /// (weak load fails, lock still cached): the tracked path falls back to the
        /// `dynamicMember` read, this one projects under the lock — same lock, same value
        /// (`clear` stores genesis into `state`), same report condition.
        @usableFromInline
        func readUntracked<T>(tl: ThreadLocals, get: (M._ModelState) -> T) -> T? {
            lock.lock()
            let hierarchyLock = _hierarchyLock
            let isDestructed = _isDestructed
            lock.unlock()
            guard let hierarchyLock else { return nil }

            hierarchyLock.lock()
            let value: T
            if isDestructed {
                tl.transitionOverrideValue = nil
                if _stateCleared, !_hasGenesis {
                    reportModelUseIssue("Reading from a fully destructed \(modelTypeName(M.self)) model with no last-seen snapshot.", .read)
                }
                value = get(state)
            } else if let override = tl.transitionOverrideValue, let typed = override as? T {
                value = typed
            } else {
                value = get(state)
            }
            hierarchyLock.unlock()
            return value
        }

        var isDestructed: Bool {
            lock { _isDestructed }
        }

        /// True when state is available for reads. Used to verify anchoring preconditions.
        var hasState: Bool {
            lock { !_stateCleared || _hasGenesis }
        }

        /// Restores `state` from `_genesisState` if the Reference was previously destroyed.
        /// Must be called before `withContextAdded` so child-model traversal can read state.
        /// The full re-anchoring reset (`_isDestructed`, generation) happens in `setContext`.
        ///
        /// Always restores genesis (not just when `_stateCleared`) so that re-anchored
        /// `static let testValue` models start from a clean initial state even while the
        /// TTL window is open from a prior test run. Without this, a test that mutated the
        /// model's state would leave those mutations visible to the next test.
        func prepareForReanchoring() {
            lock {
                guard _isDestructed, _hasGenesis else { return }
                state = _genesisState
                _stateCleared = false
            }
        }

        /// True once any `Context` has claimed this Reference (`setContext` bumps
        /// `_generation`). With no context now, the model was removed or is being torn
        /// down, rather than never anchored. Only read when reporting an issue.
        var wasEverAnchored: Bool {
            lock { _generation > 0 }
        }

        /// Marks the model as destructed. `state` retains its last-seen values for the TTL window.
        func destruct(lastParent: AnyContext.WeakParent?, lastDependencies: DependencyValues, isDependency: Bool) {
            lock {
                _isDestructed = true
                _wasDependency = isDependency
                _lastParent = lastParent
                _lastDependencies = lastDependencies
            }
        }

        /// The parent recorded at removal, while it is alive. Nil for a model that is live
        /// or was never anchored.
        var lastLiveParent: AnyContext? {
            lock { _isDestructed ? _lastParent?.parent : nil }
        }

        /// The dependencies recorded at removal, until the last-seen state is released.
        var lastDependencies: DependencyValues? {
            lock { _isDestructed ? _lastDependencies : nil }
        }

        /// Replaces `state` with genesis to release live-model references and break retain
        /// cycles after the last-seen TTL expires. Genesis is the pre-anchor state (no live
        /// child contexts) and always a valid value — a zero-filled placeholder is not, for
        /// any type carrying a class reference (e.g. SwiftUI.ScrollPosition) or an existential.
        /// If no genesis was captured the model was never anchored, so there are no retain
        /// cycles to break.
        /// `_context` is intentionally NOT cleared here — that happens in `clearStateForGeneration`
        /// (called from Context.deinit). Clearing `_context` here would make `ModelNode.isDestructed`
        /// return `true` before `onCancel` callbacks fire, causing dependency lookups to fall
        /// through to the live default instead of the test override.
        ///
        /// Must be called while the caller holds the AnyContext lock (lock order:
        /// AnyContext.lock → Reference.lock). This prevents a concurrent `Context.subscript._read`
        /// (which holds AnyContext.lock) from racing on `reference.state` while we swap it.
        /// Returns the old state for deferred release after both locks are dropped — deinits
        /// triggered by the release may re-enter AnyContext.lock, so they must not run while
        /// either lock is held.
        ///
        /// Generation-guarded: `clear` fires long after removal (the last-seen TTL task
        /// sleeps ~2 s; the non-TTL path runs from the deferred teardown-callbacks array).
        /// If this Reference has been re-anchored in the meantime (`setContext` bumped
        /// `_generation` — an undo-driven re-anchor, or a static `testValue` dependency
        /// claimed by the next test), clearing now would wipe the NEW hierarchy's live
        /// state — and race its writers, which operate under a *different* hierarchy lock
        /// than the stale caller holds. Returns nil (no-op) when outdated; `Context.deinit`'s
        /// `clearStateForGeneration` applies the same discipline.
        func clear(ifGeneration generation: Int, removedAt: UInt64? = nil) -> M._ModelState? {
            lock {
                guard generation == _generation else { return nil }
                _stateCleared = true
                _resetAfterTimeToLive = removedAt
                _lastDependencies = nil
                let old = state
                if _hasGenesis {
                    state = _genesisState
                }
                return old
            }
        }

        /// Runs `body` under the live hierarchy lock when one exists, so reads of
        /// `state` / `_stateCleared` synchronize with concurrent locked writers
        /// (property writes hold the hierarchy lock; `clear` holds it plus this
        /// Reference's lock). For read paths reached OUTSIDE any locked scope —
        /// deep-access visitors walking a value copy after `subscript.read`'s lock
        /// scope ended, frozen whole-state copies — the raw read can tear
        /// against a concurrent collection-write clearing a removed child
        /// (TSan-confirmed).
        ///
        /// With no live context, `body` runs under this Reference's own lock instead.
        /// "No context" does NOT mean "no concurrent writer": a removed model's deferred
        /// last-seen release (`clear(ifGeneration:)`) can run after its Context has
        /// deinitialised — under a test scope it waits for the scope's end, and measured
        /// that way about half of all releases find `_context` already nil. The release
        /// swaps `state` under the old hierarchy lock plus this Reference's lock, so
        /// taking this lock is what orders the read against it (an unlocked read here
        /// was a use-after-free: see `ScopeEndReleaseRaceTests`).
        ///
        /// Lock-order note: with a live context, the `_hierarchyLock` read takes and
        /// releases `Reference.lock` BEFORE the hierarchy lock is acquired — no
        /// held-across violation of the AnyContext.lock → Reference.lock convention.
        /// Without one, only `Reference.lock` is held, and `body` must take no
        /// hierarchy lock (every caller only copies `state` and reads flags).
        ///
        /// PERF: this is the per-read cost of the locked `dynamicMember` projection, paid
        /// O(N) times during collection reconciliation, so it is written for cost rather
        /// than for brevity:
        /// - it reads `_hierarchyLock` (a strong `let`-shaped leaf object) instead of the
        ///   `context` weak var, skipping `swift_weakLoadStrong`'s side-table traffic;
        /// - it takes the locks with explicit `lock()` / `unlock()` rather than
        ///   `NSLocking.callAsFunction`, whose underlying `withLock<R>` is a
        ///   non-inlinable generic in Foundation — a real call plus a reabstraction
        ///   thunk on every read.
        ///
        /// Both are pure call-shape changes; the locking discipline is byte-for-byte the
        /// one PR #50 established.
        func withHierarchyLockIfLive<R>(_ body: () -> R) -> R {
            lock.lock()
            guard let hierarchyLock = _hierarchyLock else {
                // No live context: run under this Reference's own lock, which every
                // whole-state swap (`clear`, `setContext`, `prepareForReanchoring`) holds.
                // A removed model's deferred last-seen release can run AFTER its Context
                // deinitialised (under a test scope it waits for the scope's end), so
                // "no context" does not mean "no concurrent writer".
                defer { lock.unlock() }
                return body()
            }
            lock.unlock()

            hierarchyLock.lock()
            defer { hierarchyLock.unlock() }
            return body()
        }

        /// Atomically claims this Reference for a new Context, or creates a fresh
        /// independent Reference from genesis state if this Reference is already in use
        /// by another Context (e.g. a concurrent test sharing a static `let testValue`).
        ///
        /// Returns `self` if unclaimed (`_liveContextCount == 0`), or a new forked Reference
        /// if already claimed. Either way, the returned Reference has `_liveContextCount`
        /// pre-incremented and `_isReserved` set, so the subsequent `setContext(_:)` call
        /// skips its own increment to avoid double-counting.
        func reserveOrFork() -> Context<M>.Reference {
            lock {
                if _liveContextCount == 0 {
                    _liveContextCount = 1
                    _isReserved = true
                    return self
                }
                let initialState = _hasGenesis ? _genesisState : state
                let newRef = Context<M>.Reference(modelID: .generate(), state: initialState)
                if _hasGenesis {
                    newRef._genesisState = _genesisState
                    newRef._hasGenesis = true
                }
                newRef._liveContextCount = 1
                newRef._isReserved = true
                return newRef
            }
        }

        /// Sets the context, returns the new generation. The caller (Context.init) stores the
        /// generation so Context.deinit can call `clearStateForGeneration` correctly.
        @discardableResult
        func setContext(_ context: Context) -> Int {
            lock {
                if _isDestructed {
                    // Re-anchoring a static dependency model: restore initial state from genesis.
                    // `_genesisState` holds the state at first-anchor time (correct values,
                    // no self-referencing closures). `prepareForReanchoring()` may have already
                    // restored `state`, but ensure it is set here too in case the old
                    // Context.deinit ran between prepareForReanchoring and setContext.
                    //
                    // Always restore genesis regardless of `_stateCleared` — even when the
                    // TTL window is still open (state not yet zeroed), the previous test's
                    // mutations must not bleed into the next test's anchor.
                    if _hasGenesis {
                        state = _genesisState
                        _stateCleared = false
                        _resetAfterTimeToLive = nil
                    }
                    _isDestructed = false
                    _lastParent = nil
                    _lastDependencies = nil
                } else if !_hasGenesis {
                    // First anchor: capture genesis state. At this point `withContextAdded` has
                    // run so all property values (including MIDDLE properties from user-written
                    // inits) are correct. No self-referencing closures exist yet (those are set
                    // up in onActivate, which runs after setContext returns).
                    _genesisState = state
                    _hasGenesis = true
                }
                _generation += 1
                if _isReserved {
                    // Count was pre-incremented by reserveOrFork(); just consume the reservation.
                    _isReserved = false
                } else {
                    _liveContextCount += 1
                }
                _context = context
                _hierarchyLock = context.lock
                return _generation
            }
        }

        /// Decrements `_liveContextCount` and nils `_context` when the last Context deinits.
        /// Does NOT clear `state` — it retains last-seen values for the TTL window.
        /// `clear()` is called after TTL to zero `state` and break retain cycles.
        func clearStateForGeneration(_ gen: Int) {
            lock {
                _liveContextCount -= 1
                if _liveContextCount <= 0 {
                    _liveContextCount = 0
                    _context = nil  // Eliminate race: _context must be nil whenever _liveContextCount == 0
                    _hierarchyLock = nil // Kept in lockstep with `_context` — see its doc comment.
                }
            }
        }
    }
}

let lastSeenTimeToLive: TimeInterval = 2

/// A lightweight `ModelAccess` subclass used by `Context.touch` to discover the backing storage
/// path(s) that correspond to a user-visible property path.
///
/// When `readModel[keyPath: publicPath]` is called inside `usingActiveAccess(collector)`, the
/// `@_ModelTracked`-generated `_read` accessor invokes `willAccess(from:at:)` with
/// the *backing* key path (e.g. `\._count`).  `PathCollector` records both the backing path and a
/// type-erased closure that can later call `_ModelContext.invokeDidModify` with the correct generic
/// type, bypassing the need to open an existential.
private final class PathCollector<M: Model>: ModelAccess, @unchecked Sendable {
    /// Backing storage paths (M._ModelState-level) discovered via `willAccess`.
    var paths: [PartialKeyPath<M._ModelState>] = []
    /// Type-erased closures; each calls `_ModelContext.invokeDidModify(at:)` for one path.
    var invokers: [(_ModelContext<M>) -> Void] = []

    init() { super.init(useWeakReference: false) }

    override func willAccess<N: Model, T>(from context: Context<N>, at path: @autoclosure () -> (KeyPath<N._ModelState, T> & Sendable)) -> (() -> Void)? {
        let path = path()
        // We only care about accesses on M._ModelState itself.
        guard let typedPath = path as? KeyPath<M._ModelState, T> else { return nil }
        paths.append(typedPath)
        // Capture a type-erased invoker. The cast to `& Sendable` is safe here: the call-site
        // guarantees `path` is Sendable (it arrives as `KeyPath<N._ModelState, T> & Sendable`), and after
        // the `as? KeyPath<M._ModelState, T>` downcast we still have the same Sendable key path object.
        // We use `unsafeBitCast` to reattach the Sendable marker without a dynamic check.
        let sendablePath = unsafeBitCast(typedPath, to: (KeyPath<M._ModelState, T> & Sendable).self)
        invokers.append { mc in mc.invokeDidModify(at: sendablePath)?() }
        return nil
    }
}

/// Runs `callbacks` and then drains any `threadLocals.postLockFlushes` registered during the run.
///
/// Setting `postLockFlushes` to a non-nil array before execution allows callbacks (such as the
/// `UndoCoalescer`) to defer work until after ALL per-property `onModify` callbacks in the
/// current transaction batch have completed. This guarantees that multi-property transactions
/// are merged into a single undo entry rather than one entry per changed property.
///
/// Re-entrant: if `postLockFlushes` is already non-nil (we're nested inside another
/// `runPostLockCallbacks` call), we simply run `callbacks` without wrapping, allowing the outer
/// invocation to drain the accumulated flushes.
func runPostLockCallbacks(_ callbacks: [() -> Void]?) {
    guard let callbacks else { return }
    guard threadLocals.postLockFlushes == nil else {
        // Nested call — outer invocation will drain flushes after all callbacks complete.
        for plc in callbacks { plc() }
        return
    }
    threadLocals.postLockFlushes = []
    for plc in callbacks { plc() }
    let flushes = threadLocals.postLockFlushes!
    threadLocals.postLockFlushes = nil
    for f in flushes { f() }
}

