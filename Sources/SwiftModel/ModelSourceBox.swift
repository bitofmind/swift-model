import Foundation
import Dependencies
import IssueReporting

// MARK: - _ModelAccessBox

/// Public opaque wrapper for the model's observation/visitor access reference.
///
/// 8 bytes (Optional class reference). Holds a `ModelAccessReference` after anchoring,
/// `nil` before. No pending storage — init-accessor values are stored in a thread-local
/// `PendingStorage` that is popped by `_$modelSource`'s default value.
public struct _ModelAccessBox: @unchecked Sendable {
    var _reference: ModelAccessReference?

    public init() { _reference = nil }
    init(_reference: ModelAccessReference?) { self._reference = _reference }
}

// MARK: - Storage classes

/// Transient storage for accumulating property values during `@Model` struct init.
///
/// Keyed by `AnyKeyPath` (concrete type is `WritableKeyPath<State, V>`). Values are
/// boxed in `TypedPendingValue<V>` to safely handle nil Optionals and function types.
///
/// Public because macro-generated `_makeState` factories reference `PendingStorage`
/// in their parameter type.
public final class PendingStorage<State>: @unchecked Sendable {
    var storage: [AnyKeyPath: PendingValue] = [:]
    let pendingID: ModelID = .generate()
    /// The key path `hasValue(for:)` most recently reported absent. Lets the framework name
    /// the offending property when a construction frame is used before it is complete.
    private(set) var missingPath: AnyKeyPath?

    public func value<V>(for path: WritableKeyPath<State, V>) -> V {
        guard let entry = storage[path] as? TypedPendingValue<V> else {
            fatalError(Self.neverAssignedMessage(for: path, modelType: nil))
        }
        return entry.value
    }

    func value<V>(for path: WritableKeyPath<State, V>, modelType: Any.Type) -> V {
        guard let entry = storage[path] as? TypedPendingValue<V> else {
            fatalError(Self.neverAssignedMessage(for: path, modelType: modelType))
        }
        return entry.value
    }

    public func value<V>(for path: WritableKeyPath<State, V>, default defaultValue: @autoclosure () -> V) -> V {
        guard let entry = storage[path] as? TypedPendingValue<V> else {
            return defaultValue()
        }
        return entry.value
    }

    /// Whether `path` has been assigned. Used by the macro-generated `_makeState` to decide
    /// whether the frame is complete; records the first absent path so a later trap can name it.
    public func hasValue<V>(for path: WritableKeyPath<State, V>) -> Bool {
        if storage[path] != nil { return true }
        missingPath = path
        return false
    }

    func box<V>(for path: WritableKeyPath<State, V>) -> TypedPendingValue<V>? {
        storage[path] as? TypedPendingValue<V>
    }

    func store<V>(_ path: WritableKeyPath<State, V>, _ value: V) {
        storage[path] = TypedPendingValue(value)
    }

    func contains(_ path: AnyKeyPath) -> Bool {
        storage[path] != nil
    }

    /// The diagnostic for a construction frame used as a whole while a required property
    /// is still unassigned (the model was anchored, copied, or read as a whole before its
    /// `init` assigned every property that has no default value).
    func neverAssignedMessage(modelType: Any.Type) -> String {
        Self.neverAssignedMessage(for: missingPath, modelType: modelType)
    }

    static func neverAssignedMessage(for path: AnyKeyPath?, modelType: Any.Type?) -> String {
        let property = path.map { p -> String in
            let full = String(describing: p)
            return full.split(separator: ".").last.map(String.init) ?? full
        } ?? "<unknown>"
        let owner = modelType.map { "\($0)" } ?? "@Model"
        return "\(owner): property '\(property)' was never assigned during init. " +
            "Every init must assign it (or give it a default value) before the model is read, copied, or anchored."
    }
}

// MARK: - Internal pending-value box

/// Type-erased base for a single pending property value.
class PendingValue: @unchecked Sendable {
    fileprivate init() {}
}

/// Typed subclass that preserves the concrete type `V`. `value` is mutable so an in-place
/// mutation in a user-written init body (`self.items.append(x)` before the frame is complete)
/// can yield straight into the frame — see `Reference._pendingBox`.
final class TypedPendingValue<V>: PendingValue, @unchecked Sendable {
    var value: V
    init(_ v: V) { value = v; super.init() }
}

// (SourceKind enum removed in Phase 3 — replaced by _ModelSourceBox.reference + _isLive)
// (_StateHolder removed in Phase 4 — replaced by non-optional Reference.state + _stateCleared)

// MARK: - _ModelSourceBox

// MARK: - _StateObserver

/// Zero-size Observable wrapper for `_State` keypaths.
///
/// `ObservationRegistrar.access/willSet/didSet` require `Subject: Observable`.
/// `_State` itself can't conform to `Observable` (iOS 17+ availability vs iOS 14+ struct).
/// This wrapper provides an Observable subject type with `@dynamicMemberLookup` so that
/// `\_StateObserver<_State>.count` is a valid keypath for registrar calls.
///
/// The subscripts are never called — only used for keypath construction. With the shared
/// tree registrar (one `ObservationRegistrar` pair for the whole model hierarchy), per-instance
/// and per-property identity is encoded in the keypath subscript arguments so that each
/// `(registrar, keyPath)` pair is unique, preserving fine-grained observation semantics.
@available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *)
struct _StateObserver<State>: Observable, Sendable {
    // Every subscript takes ONE argument. A key path's hash covers only the first
    // argument of a multi-argument subscript, so `[contextID:propID:]` hashed every
    // property of a context alike, and `[environmentKey:modelID:]` every model reading
    // the same key alike. The registrar keeps its tracked key paths in one dictionary,
    // so 400 rows reading one environment key made a 400-long collision chain, scanned
    // with `AnyKeyPath ==` on every tracking install and cancel.

    /// Per-instance + per-property subscript for direct state paths. Built once per
    /// (context, property) by `Context.observerToken(_:)`.
    /// Never called — used only for keypath construction.
    subscript(property _: _ObserverPropertyKey) -> AnyHashable { fatalError() }

    /// Synthetic subscripts for non-`_State` observation paths. The model's id is part
    /// of the key so that the tree's shared registrar tells models apart.
    /// Never called — used only for keypath construction.
    subscript(environmentKey _: _ObserverStorageKey) -> AnyHashableSendable { fatalError() }
    subscript(preferenceKey _: _ObserverStorageKey) -> AnyHashableSendable { fatalError() }
    subscript(parentsOf _: ModelID) -> [ModelID] { fatalError() }
    subscript(memoizeKey _: _ObserverStorageKey) -> AnyHashableSendable { fatalError() }
}

/// A context's address (`ObjectIdentifier` bit pattern) and a property's tracked index:
/// the `_StateObserver` subscript argument for a direct state path.
struct _ObserverPropertyKey: Hashable, Sendable {
    var contextID: UInt
    var propID: UInt
}

/// The key of a context's cached synthetic registrar key path (`Context._syntheticObserverTokens`).
///
/// Storage and memoize keys are `AnyHashableSendable`, whose `==` builds two `AnyHashable`s
/// (most of an uncached environment read's cost when it keyed this table). Their usual
/// value is a `FileAndLine`, the declaration's source location, which is kept unboxed here
/// so that a lookup hashes and compares a few integers and a pointer.
struct _SyntheticObserverSlot: Hashable, Sendable {
    enum Kind: UInt8, Hashable, Sendable { case environment, preference, memoize }
    enum Key: Hashable, Sendable {
        case location(FileAndLine)
        case other(AnyHashableSendable)
    }
    var kind: Kind
    var key: Key

    init(kind: Kind, key: AnyHashableSendable) {
        self.kind = kind
        if let location = key.base as? FileAndLine {
            self.key = .location(location)
        } else {
            self.key = .other(key)
        }
    }
}

/// A storage, preference or memoize key and the model it belongs to: the `_StateObserver`
/// subscript argument for those paths.
struct _ObserverStorageKey: Hashable, Sendable {
    var key: AnyHashableSendable
    var modelID: ModelID
}

// MARK: - _ModelStateType

/// Default `_ModelState` for `Model` types without any tracked `var` properties (non-macro types
/// or macro types with only `let` fields). Conforms to `_ModelStateType` so generic code can
/// always constrain `M._ModelState: _ModelStateType` without a special-case for `Void`.
public struct _EmptyModelState: _ModelStateType, Sendable {}

/// Marker protocol conformed to by the `_State` struct of every `@Model` type.
///
/// Provides stub subscripts for synthetic observation paths that live on the state struct
/// rather than on the model itself. These subscripts are **keypath-only** — they are never
/// called for their value. They exist so that `\M._ModelState[environmentKey: key]` etc.
/// form valid `KeyPath<M._ModelState, T>` expressions for use in `modifyCallbacksStore` and
/// `ModelAccess.willAccess/didModify`.
///
/// The `_metadata` and `_preference` subscripts expose writable `WritableKeyPath` forms so
/// that `TestAccess`'s `apply` closure can write through them. The setter is intentionally
/// a no-op — context storage lives in `AnyContext.contextStorage`, not in the `_State` struct.
///
/// ## Tracked-property index table
///
/// Every tracked property — exactly the stored fields of the macro-generated `_State`, in
/// declaration order — has a stable zero-based index. The `@Model` macro emits
/// `_trackedPropertyCount` and `_trackedPropertyKeyPaths` on `_State`; the defaults below
/// serve `_EmptyModelState` and non-macro conformers (`0` / `[]` / `nil`).
///
/// This is framework-facing (the `_` prefix means not API). The macro-generated accessors
/// pass this index — as an `Int` literal — to the `_ModelSourceBox` read/write subscripts,
/// and `Context` keys its per-context tables by it: the `ObservationRegistrar` identity
/// tokens (`observerToken(_:)`), the `onModify` callbacks on tracked properties and the
/// `observeModifications` exclusions. The `\_State.prop` literal is still passed, but as an
/// autoclosure that only the key-path-keyed consumers (a `TestAccess` or debug collector,
/// undo) ever evaluate: `_swift_getKeyPath` retains one process-wide
/// object per literal from every core, which is what made eight threads reading eight
/// unrelated models scale so badly.
///
/// The members are computed, not `static let`s: `PartialKeyPath` is not `Sendable`, and Swift
/// forbids static stored properties in generic types (a generic `@Model`, or one nested in a
/// generic type, makes `_State` generic). `Context` therefore builds `_trackedPropertyKeyPaths`
/// once per context and keeps it (`trackedPath(_:)` / `trackedIndex(of:)`); the
/// `_trackedPropertyIndex(of:)` default below is the same identity-then-structural scan for
/// callers without a context — a registration-time cost, never a per-access one.
public protocol _ModelStateType {
    /// Number of tracked properties, i.e. the number of stored fields of `_State`.
    /// Emitted by the macro as a literal so callers can size tables without building the array.
    static var _trackedPropertyCount: Int { get }

    /// Index → key path, in declaration order. `_trackedPropertyKeyPaths[i]` is the key path
    /// of the property with index `i`. Each call builds the array; call it at registration
    /// time and keep the result, never per access.
    static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] { get }

    /// Key path → index. `nil` for anything that is not a tracked property (the identity path,
    /// synthetic subscripts, or any key path into a non-macro conformer).
    static func _trackedPropertyIndex(of path: PartialKeyPath<Self>) -> Int?
}

public extension _ModelStateType {
    static var _trackedPropertyCount: Int { 0 }
    static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] { [] }

    static func _trackedPropertyIndex(of path: PartialKeyPath<Self>) -> Int? {
        let paths = _trackedPropertyKeyPaths
        // Identity first: the macro's own literals are usually the same process-wide object
        // as the caller's. `==` on key paths is a structural component walk.
        if let index = paths.firstIndex(where: { $0 === path }) { return index }
        return paths.firstIndex(where: { $0 == path })
    }
}

public extension _ModelStateType {
    // Synthetic read-only paths — keypath construction only, never called.
    subscript(environmentKey _: AnyHashableSendable) -> AnyHashableSendable { fatalError() }
    subscript(preferenceKey _: AnyHashableSendable) -> AnyHashableSendable { fatalError() }
    subscript(memoizeKey _: AnyHashableSendable) -> AnyHashableSendable { fatalError() }
}

extension _ModelStateType {
    // Writable stub paths for typed TestAccess snapshot tracking, indexed by the storage's key.
    // The getter is never called (precomputedStorageValue thread-local provides the value).
    // The setter is a no-op (context storage lives outside _State).
    //
    // The index is deliberately the non-generic key, not the `ContextStorage<V>` /
    // `PreferenceStorage<V>`: those embed a `defaultValue: V`, and a key path formed in generic
    // code whose index layout depends on `V` is misread by the Swift compiler when `V` is
    // aligned beyond a pointer (`UInt64`/`Double` on wasm32, SIMD types on 64-bit).
    // See `OverAlignedKeyPathIndexTests`.
    subscript<V>(_metadata _: AnyHashableSendable) -> V {
        get { fatalError() }
        set {}
    }
    subscript<V>(_preference _: AnyHashableSendable) -> V {
        get { fatalError() }
        set {}
    }

    // Internal-only: `_ParentsObservationKey` is an internal type so this subscript
    // cannot be public. Only accessed via `\M._ModelState[_parentsObservationKey: ...]`
    // inside the framework.
    subscript(_parentsObservationKey _: _ParentsObservationKey) -> [ModelID] { fatalError() }
}

// MARK: - _ModelSourceBox

/// Public opaque wrapper for the model's backing Reference and access mode.
///
/// 8 bytes: a 2-case enum whose cases both carry a class reference. Swift encodes the
/// discriminant in the spare low bits of the pointer (heap objects are ≥8-byte aligned,
/// so bits 0–2 are always 0), so the whole enum fits in one word.
///
/// **Routing**:
/// - `.live`: always reads/writes directly from `reference.state`, bypassing context routing.
///   Used for `_modelSeed` and other internal direct-access copies that must not trigger
///   observation or go through the context lock. (Formerly `_isLive == true`.)
/// - `.regular` with `reference.context != nil`: anchored — reads/writes route through
///   Context for observation tracking and lock-protected state updates.
/// - `.regular` with `reference.context == nil && !reference.isSnapshot && !reference.isRemoved`: pre-anchor
///   or re-anchorable destructed model — direct reads/writes, no lock needed.
/// - `.regular` with `reference.isSnapshot`: frozen snapshot — reads are direct;
///   writes are no-ops (with `reportIssue`) unless `isApplyingSnapshot` is set.
///
/// **Pending storage design**:
/// Init accessors store values to a thread-local `PendingStorage` via `_threadLocalStore`.
/// At pop time (`_threadLocalStoreAndPop` or `_popFromThreadLocal`), the frame is handed
/// to a Reference together with the macro-generated `_makeState` factory. The Reference
/// builds `_State` at once when the frame is complete; in a user-written init that still
/// has required (no-default) properties to assign, it keeps the frame and builds `_State`
/// the moment the init body's last required assignment lands. Either way the result is a
/// `.regular` source box. All pre-anchor copies share the same
/// Reference. `_transitionToLive()` switches the case to `.live` for internal copies.
@dynamicMemberLookup
public struct _ModelSourceBox<M: Model>: @unchecked Sendable {
    /// Two-case enum that packs into 8 bytes via spare pointer bits.
    @usableFromInline enum _Mode {
        case live(Context<M>.Reference)    // bypass context routing (internal direct-access)
        case regular(Context<M>.Reference) // normal routing
    }
    @usableFromInline var _mode: _Mode

    @inlinable var reference: Context<M>.Reference {
        switch _mode { case .live(let r), .regular(let r): return r }
    }
    @inlinable var _isLive: Bool {
        if case .live = _mode { return true }
        return false
    }

    // MARK: dynamicMemberLookup

    public subscript<T>(dynamicMember path: WritableKeyPath<M._ModelState, T>) -> T {
        get {
            // Read under the live hierarchy lock, exactly as `_modelState` does — the raw
            // version of this read is a MEMORY-SAFETY bug, not just a staleness one.
            // `Reference.clear(ifGeneration:)` swaps `state` for `_genesisState` under the
            // hierarchy lock; a key-path projection loads the slot and only THEN retains what
            // it loaded, so a clear that drops the old state's last reference in between hands
            // this retain an already-freed object. Same failure shape as the write-path bug
            // fixed by `_snapshotUnderLock`, and just as invisible to the sanitizers
            // (`swift_getAtKeyPath` and the value witness are uninstrumented `libswiftCore`).
            // TSan only ever caught the `_stateCleared` / `_hasGenesis` halves of it, because
            // those are plain `Bool`s it can see.
            //
            // The `_stateCleared` check and the projection must be in the SAME locked scope:
            // checking the flag and then projecting outside the lock just moves the TOCTOU.
            //
            // `withHierarchyLockIfLive` takes the hierarchy lock when a context is
            // discoverable, and this Reference's own lock when it is not: a removed model's
            // deferred `clear(ifGeneration:)` can run after its Context deinitialised (see
            // its doc comment). The issue report stays OUTSIDE the lock (`reportIssue` can
            // re-enter model reads).
            //
            // PERF: for non-snapshot references this costs one hierarchy-lock acquisition.
            // The anchored+tracked path is unaffected (it already locks via
            // `Context.readLocked`). `withHierarchyLockIfLive` has since
            // been cut to roughly the lock pair itself — it caches the lock strongly rather
            // than resolving the weak `_context`, and takes both locks without Foundation's
            // non-inlinable generic `withLock`. Pre-anchor reads are back to their pre-lock
            // cost; the `forceDirectAccess` per-element `.id` read used by collection
            // reconciliation is now *below* it, because the traversal sites also stopped
            // entering the thread-local scope through the keypath-based `withValue` helper.
            //
            // Do NOT try to recover the remaining lock pair by hoisting to the traversal
            // via `hierarchyLockHeld`: an element met mid-walk can still be anchored in a
            // DIFFERENT hierarchy, guarded by a different lock (hence the
            // `existing.lock === lock` guards in `childFastPathLocked` / `childContext`).
            // This call locks that element's own hierarchy; a `hierarchyLockHeld` skip
            // would hold an unrelated lock and reopen the use-after-free.
            //
            // Snapshot references (frozen copies) short-circuit: `clear()` only ever runs
            // against a Context's own reference and a snapshot has no context, so no concurrent
            // clearer can exist. `_snapshotLifetime` is an immutable `let`, so this check needs
            // no lock and skips the lock resolution entirely.
            _directRead({ $0[keyPath: path] }, path: { path })
        }
        set {
            if _isLive || (reference.context == nil && !reference.isSnapshot && !reference.isRemoved && !reference.hasLazyContextCreator) {
                // Pre-anchor or internal direct-access: write directly to reference.state.
                reference.state[keyPath: path] = newValue
            } else if reference.acceptsSnapshotWrite {
                // A frozen copy's own build, or TestAccess's mirror of the last state.
                reference.state[keyPath: path] = newValue
            } else if reference.lifetime == .frozenCopy, threadLocals.isApplyingSnapshot {
                // SwiftModel's own code writing to a built frozen copy: user code is told
                // "Modifying a frozen copy … is not allowed" instead.
                reportIssue("Writing to a frozen copy of \(modelTypeName(M.self))\(propertyLabel(path)) after it was built — this is a bug in SwiftModel.")
            }
            // Anchored writes go through _ModelContext subscript; snapshots are immutable.
        }
    }

    /// The read of one property for every source that is NOT a live anchored model:
    /// snapshots, the pre-anchor Reference, `.live` internal copies and `forceDirectAccess`
    /// traversals — the body of the `dynamicMember` getter (see its comment for the locking
    /// rationale), with the projection supplied as `get` so that the materialised-state
    /// branches need no key path. `path` is formed only for the construction-frame read
    /// inside a user-written init (`_readPending`), which is keyed by key path.
    @usableFromInline
    func _directRead<T>(_ get: (M._ModelState) -> T, path: () -> WritableKeyPath<M._ModelState, T>) -> T {
        if reference.isSnapshot {
            return get(reference.state)
        }
        // Inside a user-written init body whose required properties aren't all assigned
        // yet there is no `_State` value at all — read the property from the
        // construction frame (traps naming the property if it isn't assigned either).
        if !reference._hasMaterializedState {
            return reference._readPending(path())
        }
        let (readFromClearedModel, resetAfterTimeToLive, value) = reference.withHierarchyLockIfLive { () -> (Bool, UInt64?, T) in
            if reference._stateCleared {
                return (!reference._hasGenesis, reference._resetAfterTimeToLive, reference._hasGenesis ? get(reference._genesisState) : get(reference.state))
            }
            return (false, nil, get(reference.state))
        }
        if readFromClearedModel {
            reportModelUseIssue("Reading from a fully destructed \(modelTypeName(M.self)) model\(propertyLabel(path())) with no last-seen snapshot.", .read)
        }
        // SwiftModel's own reads (`.live` copies, `forceDirectAccess` traversals) aren't
        // the app's: only a user read of the reset state is reported.
        if let removedAt = resetAfterTimeToLive, !_isLive, !threadLocals.forceDirectAccess {
            reportReadAfterReset(M.self, path(), removedAt: removedAt)
        }
        return value
    }

    /// Exposes the full `_State` value for direct read/write.
    /// Read works for all sources. Write only takes effect for pre-anchor, live, and
    /// frozen-copy sources when `isApplyingSnapshot` is set (TestAccess snapshot writes).
    public var _modelState: M._ModelState {
        get {
            // Read under the live hierarchy lock: this getter is reached by
            // deep-access visitors OUTSIDE any locked scope (the value copy is
            // walked after `subscript.read`'s lock scope ended), where the raw
            // whole-struct read can tear against a concurrent collection write's
            // `Reference.clear()` of a removed child (TSan-confirmed). The issue
            // report happens outside the lock.
            let (readFromClearedModel, value) = reference.withHierarchyLockIfLive { () -> (Bool, M._ModelState) in
                if reference._stateCleared {
                    return (!reference._hasGenesis, reference._hasGenesis ? reference._genesisState : reference.state)
                }
                return (false, reference.state)
            }
            if readFromClearedModel {
                reportIssue("Reading _modelState from a cleared \(modelTypeName(M.self)) model — this is a bug in SwiftModel.")
            }
            return value
        }
        nonmutating set {
            if _isLive || (reference.context == nil && !reference.isSnapshot && !reference.isRemoved && !reference.hasLazyContextCreator) {
                reference.state = newValue
            } else if reference.acceptsSnapshotWrite {
                reference.state = newValue
            }
        }
    }

    /// Writes `value` directly to `reference.state[keyPath: path]` for frozen-copy sources.
    /// Called by TestAccess.didModify to update `lastState` without going through composed
    /// WritableKeyPath + nonmutating-setter chains, which can silently no-op on Linux.
    public func _writeToFrozenState<T>(_ path: WritableKeyPath<M._ModelState, T>, _ value: T) {
        guard reference.lifetime == .frozenCopy else { return }
        guard reference._frozenBuildKey == FrozenBuildKey.mirror else {
            reportIssue("Writing to a frozen copy of \(modelTypeName(M.self)) that isn't a test mirror (build \(reference._frozenBuildKey)) — this is a bug in SwiftModel.")
            return
        }
        reference.state[keyPath: path] = value
    }

    /// Stores a value into the Reference directly (if pre-anchor and unlinked) — into `state`,
    /// or into the construction frame while a user-written init body is still assigning
    /// required properties. Used by willSet/didSet `nonmutating set` to short-circuit writes
    /// before anchoring.
    @discardableResult
    public func _storePendingIfNeeded<T>(_ path: WritableKeyPath<M._ModelState, T>, _ value: T) -> Bool {
        guard !_isLive, reference.context == nil, !reference.isSnapshot, !reference.hasLazyContextCreator else { return false }
        reference._writeDirect(path, value)
        return true
    }

    // MARK: Thread-local pending storage

    /// **First/Only property**: opens a NEW pending frame on the thread-local stack.
    /// Index 0's accessor is always the first store of its construction (memberwise
    /// inits assign in declaration order; user-written inits fire accessors only from
    /// prologue default evaluation, which also runs in declaration order), so it must
    /// never merge into a same-type frame left open by an enclosing construction — see
    /// `_PendingStack`.
    public static func _threadLocalStoreFirst<V>(_ path: WritableKeyPath<M._ModelState, V>, _ value: V) {
        _PendingStack.storeFirst(path, value)
    }

    /// **Middle property** init-accessor: stores the value on the thread-local pending stack
    /// for the construction currently being accumulated.
    ///
    /// A middle init-accessor's value ALWAYS belongs to the instance being constructed, so it
    /// is always stacked (the last property's `_threadLocalStoreAndPop` / `_popFromThreadLocal`
    /// pops the accumulated values to build the new instance's `_State`).
    ///
    /// History — the "OrLatest" in the name refers to a since-removed thread-local
    /// (`_PendingStackBox.latest`) this previously wrote directly into when set, to support
    /// "phase-2" setter writes after a user-written init created the Reference. But `latest`
    /// PERSISTED across constructions and was cleared only by the index-0 property's
    /// `_threadLocalStoreFirst`. When the index-0 tracked property has no default and is
    /// assigned in the init body (e.g. the first `var` set in a custom `init`, as happens
    /// when the declared-first stored property is a `let` excluded from tracking), that
    /// clear never fired — so a *fresh* construction's middle init-accessors found a stale
    /// `latest` pointing at a PRIOR, still-live instance and wrote their birth values (e.g. an
    /// optional `@Model` child = nil) straight into it, with no observable setter call. That
    /// silently reset an existing live model's state when a sibling was constructed. Stacking is
    /// unconditionally correct for a middle init-accessor; the write-to-`latest` branch was
    /// unreachable for every model shape across the test suite, so the read path (and later
    /// the by-then write-only `latest` property itself) was removed. The name is kept because
    /// it's baked into macro-expanded client code.
    public static func _threadLocalStoreOrLatest<V>(_ path: WritableKeyPath<M._ModelState, V>, _ value: V) {
        _PendingStack.store(path, value)
    }

    /// **Last/Only property**: stores the value, pops the `PendingStorage` from the
    /// thread-local stack, builds `_State` via factory, and creates a pre-anchor Reference.
    public static func _threadLocalStoreAndPop<V>(_ path: WritableKeyPath<M._ModelState, V>, _ value: V, _ factory: @escaping (PendingStorage<M._ModelState>) -> M._ModelState?) -> _ModelSourceBox {
        _PendingStack.store(path, value)
        let pending = _PendingStack.popOrCreate(M._ModelState.self)
        let ref = Context<M>.Reference(modelID: pending.pendingID, pending: pending, factory: factory)
        return _ModelSourceBox(reference: ref)
    }

    /// Pops the thread-local pending storage, builds `_State` via factory, and creates
    /// a pre-anchor source box with a Reference.
    /// Used as the default value for `_$modelSource` — fires after all init accessors.
    public static func _popFromThreadLocal(_ factory: @escaping (PendingStorage<M._ModelState>) -> M._ModelState?) -> _ModelSourceBox {
        let pending = _PendingStack.popOrCreate(M._ModelState.self)
        let ref = Context<M>.Reference(modelID: pending.pendingID, pending: pending, factory: factory)
        return _ModelSourceBox(reference: ref)
    }

    // MARK: Initialisers

    /// Creates a source box from a Reference. `isLive` defaults to `false` (pre-anchor or user-facing).
    init(reference: Context<M>.Reference, isLive: Bool = false) {
        _mode = isLive ? .live(reference) : .regular(reference)
    }

    /// Used by `shallowCopy` / `frozenCopy`.
    init(frozen state: M._ModelState, id: ModelID) {
        _mode = .regular(Context<M>.Reference(modelID: id, state: state, lifetime: .frozenCopy, buildKey: threadLocals.frozenBuildKey))
    }

    // MARK: Live transition

    /// Switches this source box to a live/internal direct-access copy (formerly `.live` SourceKind).
    /// Reads/writes bypass context routing — used for `_modelSeed` and internal copies.
    public mutating func _transitionToLive() {
        _mode = .live(reference)
    }

    /// Returns the Reference when anchored (context non-nil) or live. Returns nil for
    /// pre-anchor unlinked copies. Used to check if the source can be used for context routing.
    var _liveReference: Context<M>.Reference? {
        (_isLive || reference.context != nil) ? reference : nil
    }

    /// Returns the backing Reference for any source state.
    var _anyReference: Context<M>.Reference { reference }

    // MARK: Model identity

    var modelID: ModelID { reference.modelID }

}

// MARK: - Direct property access subscripts

// The macro-generated accessors of every tracked property call the subscripts below with
// the property's tracked INDEX (an `Int` literal), its projection `get: { $0.prop }`, its
// write-back `set: { $0.prop = $1 }` and — as an autoclosure — its key path:
//
//     _read { yield _$modelSource[read: 3, access: _$modelAccess, get: { $0.count }, path: \_State.count] }
//     nonmutating set { _$modelSource[write: 3, access: _$modelAccess, get: { $0.count }, set: { $0.count = $1 }, path: \_State.count] = newValue }
//     nonmutating _modify { yield &_$modelSource[write: 3, access: _$modelAccess, get: { $0.count }, set: { $0.count = $1 }, path: \_State.count] }
//
// The closures are non-escaping and capture nothing (a function pointer and a null
// context), so the anchored hot path projects the value with one indirect call and never
// touches a key path: no `_swift_getKeyPath` — which retains one process-wide object per
// literal from whichever core is reading — no `swift_getAtKeyPath`, and no key-path hash.
// `Context` keys its per-context observer tokens and `onModify` callbacks by the index.
// The key path is evaluated only where something is keyed by it: the pre-anchor
// construction frame, a `TestAccess` / debug collector, undo.

extension _ModelSourceBox {

    /// Resolves the modify context for writes.
    /// Returns the Context when this is a live anchored model.
    /// Returns nil (with `reportIssue` for snapshots and removed models) when writes should
    /// be direct or no-ops. A removed model's write is a no-op; pass `reportRemoved: false`
    /// when the caller reports it itself, once it knows the write changes the value.
    func _modifyContext(accessBox: _ModelAccessBox, reportRemoved: Bool = true, path: @autoclosure () -> AnyKeyPath? = nil) -> Context<M>? {
        if _isLive {
            return nil  // internal direct-access copy — bypass context
        }
        let (liveContext, isRemoved) = reference.writeTarget
        if isRemoved {
            if reportRemoved { _reportRemovedWrite(path: path()) }
            return nil
        }
        if let context = liveContext { return context }
        // Try lazy materialization before falling through to pre-anchor/snapshot path.
        if let context = reference.materializeLazyContext() { return context }
        // No live context — check for snapshot (warn) vs pre-anchor (silent).
        if reference.isSnapshot {
            switch reference.lifetime {
            case .frozenCopy:
                if !threadLocals.isApplyingSnapshot {
                    reportModelUseIssue("Modifying a frozen copy of \(modelTypeName(M.self))\(propertyLabel(path())) is not allowed and has no effect", .write)
                }
            default:
                break
            }
        }
        return nil
    }

    /// A write to a removed model has no effect. Reported unless it is expected: a
    /// SwiftUI binding writing back after its model went away, or the model's own work
    /// cleaning up as the removal cancels it, its teardown handlers included (see
    /// `ModelAccess.isRemovedModelWork`).
    /// What is left is work that outlived the model and most likely meant to write to
    /// the model that replaced it.
    ///
    /// The report names the property and the writer (see `reportModelUseIssue`).
    func _reportRemovedWrite(path: AnyKeyPath?) {
        guard !threadLocals.isBindingWrite, !threadLocals.isApplyingSnapshot, !ModelAccess.isRemovedModelWork else { return }
        reportModelUseIssue("Modifying a removed \(modelTypeName(M.self)) model\(propertyLabel(path)) is not allowed and has no effect: it was already removed from its tree. Work that outlives a model (a Task, a callback, another model's work) should write to the model that replaced it, or use `node.ifAlive` when the write may come after the removal.", .write)
    }

    // MARK: Read subscripts

    // All four read subscripts are plain getters (a `_read` coroutine nested inside
    // `Context`'s own used to heap-allocate its frame on every read; the Context-level
    // read always materialised the projection into a local before yielding, so returning
    // it by value is the same copy without the frame — see `Context.trackedRead`).
    //
    // Shape shared by all four: `threadLocals` is resolved ONCE (one `pthread_getspecific`)
    // and passed down; the `withUntrackedModelReads` branch is tested BEFORE the weak
    // `reference.context` load and served by `Reference.readUntracked`, which needs
    // nothing from the Context object; the tracked branch resolves the Context AND the
    // property's registrar token in one Reference-lock window
    // (`liveContextAndObserverToken`) and hands both to `trackedRead`, which registers the
    // access before it reads (see its doc comment). `readUntracked` returns nil under
    // exactly the condition `liveContextAndObserverToken` does (`_hierarchyLock` is kept in
    // lockstep with `_context`), and the fallback in both cases is `_directRead`.

    @_disfavoredOverload
    public subscript<T>(read index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> T, path path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        @inlinable
        get {
            let tl = threadLocals
            if tl.forceDirectAccess || _isLive {
                return _directRead(get, path: path)
            }
            if tl.untrackedReads {
                // withUntrackedModelReads scope: lock-protected raw read, no observation.
                if let value = reference.readUntracked(tl: tl, get: get) { return value }
                return _directRead(get, path: path)
            }
            if let live = reference.liveContextAndObserverToken(index) {
                return live.0.trackedRead(index, token: live.1, accessBox: accessBox, tl: tl, get: get, path: path())
            }
            return _directRead(get, path: path)
        }
    }

    public subscript<T: Model>(read index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> T, path path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        get {
            let tl = threadLocals
            if tl.forceDirectAccess || _isLive {
                return _directRead(get, path: path)
            }
            if tl.untrackedReads {
                // withUntrackedModelReads scope: lock-protected raw read,
                // no observation, no child access stamping.
                if let value = reference.readUntracked(tl: tl, get: get) { return value }
                return _directRead(get, path: path)
            }
            if let live = reference.liveContextAndObserverToken(index) {
                let access = accessBox._reference?.access ?? ModelAccess.current
                let value: T = live.0.trackedRead(index, token: live.1, accessBox: accessBox, tl: tl, get: get, path: path())
                return value.withAccessIfPropagateToChildren(access)
            }
            return _directRead(get, path: path)
        }
    }

    public subscript<T: ModelContainer>(read index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> T, path path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        get {
            let tl = threadLocals
            if tl.forceDirectAccess || _isLive {
                return _directRead(get, path: path)
            }
            if tl.untrackedReads {
                // withUntrackedModelReads scope: lock-protected raw read,
                // no observation, no deep access stamping.
                if let value = reference.readUntracked(tl: tl, get: get) { return value }
                return _directRead(get, path: path)
            }
            if let live = reference.liveContextAndObserverToken(index) {
                let access = accessBox._reference?.access ?? ModelAccess.current
                let deepAccess = access.flatMap { $0.shouldPropagateToChildren ? $0 : nil }
                let value: T = live.0.trackedRead(index, token: live.1, accessBox: accessBox, tl: tl, get: get, path: path())
                if let deepAccess {
                    return value.withDeepAccess(deepAccess)
                }
                return value
            }
            return _directRead(get, path: path)
        }
    }

    /// Handles `MutableCollection` properties whose element type is `Model & Identifiable & Sendable`
    /// but that do NOT conform to `ModelContainer` (e.g. `IdentifiedArray<Model>`).
    /// Disfavored so that when the collection also conforms to `ModelContainer`, the
    /// `subscript<T: ModelContainer>(read:)` overload wins and applies full recursive `withDeepAccess`.
    @_disfavoredOverload
    public subscript<C: MutableCollection>(read index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> C, path path: @autoclosure () -> WritableKeyPath<M._ModelState, C>) -> C
        where C.Element: Model & Identifiable & Sendable, C.Index: Sendable, C.Element.ID: Sendable {
        get {
            let tl = threadLocals
            if tl.forceDirectAccess || _isLive {
                return _directRead(get, path: path)
            }
            if tl.untrackedReads {
                // withUntrackedModelReads scope: lock-protected raw read,
                // no observation, no per-element access stamping.
                if let value = reference.readUntracked(tl: tl, get: get) { return value }
                return _directRead(get, path: path)
            }
            if let live = reference.liveContextAndObserverToken(index) {
                let access = accessBox._reference?.access ?? ModelAccess.current
                let value: C = live.0.trackedRead(index, token: live.1, accessBox: accessBox, tl: tl, get: get, path: path())
                guard let access, access.shouldPropagateToChildren else { return value }
                var result = value
                for index in result.indices {
                    result[index] = result[index].withAccessIfPropagateToChildren(access)
                }
                return result
            }
            return _directRead(get, path: path)
        }
    }

    // MARK: Locked state projection

    /// Projects a property out of `context.reference.state` while holding the
    /// hierarchy lock, and returns the resulting value.
    ///
    /// **Every `@Model`-child write path needs this.** Each one runs its
    /// `stateTransaction` (read, mutate, write back — all under the hierarchy lock)
    /// and then, once the lock has been *released*, re-reads the stored child to
    /// activate it. A raw `context.reference.state` read at that
    /// point races a concurrent writer's locked write-back on the same property, and
    /// that is a **memory-safety** bug rather than a staleness one: the
    /// projection loads the slot and only *then* retains what it loaded, so a writer
    /// that drops the old child's last reference in between hands this retain an
    /// already-freed object. The observed failure is a `SIGSEGV` inside `swift_retain`
    /// under `initializeWithCopy` ← the projection ← the re-activation closure.
    /// Multi-word stored values (an `IdentifiedArray`, say) can additionally be read
    /// half-updated.
    ///
    /// Neither sanitizer sees this: both the load and the retain happen inside
    /// uninstrumented `libswiftCore` (the value witness), so
    /// TSan and ASan are structurally blind to it. Don't take a clean sanitizer run as
    /// evidence that an unlocked `reference.state` read is safe.
    ///
    /// Hold the lock for the projection **only**. `activate()` / `onActivate()` must
    /// run outside it, as they always have. The returned value may therefore be stale
    /// by the time it is activated — that is inherent to re-activating outside the
    /// transaction, and harmless: `onActivate()` refuses to resurrect a
    /// concurrently-destructed context, so a stale child is a no-op.
    @inline(__always)
    private func _snapshotUnderLock<T>(_ context: Context<M>, _ get: (M._ModelState) -> T) -> T {
        context.lock.lock()
        defer { context.lock.unlock() }
        return get(context.reference.state)
    }

    // MARK: Modify subscripts

    @_disfavoredOverload
    public subscript<T>(write index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> T, set set: (inout M._ModelState, T) -> Void, path path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        _read { fatalError("Use read subscript for reads") }
        nonmutating _modify {
            guard let context = _modifyContext(accessBox: accessBox, path: path()) else {
                if _isLive {
                    // Live (internal direct-access): storage is fully initialised.
                    // Local-copy + write-back keeps the user's mutation expression
                    // from running while `reference.state` is exclusively borrowed —
                    // see `Context.beginDirectWrite`.
                    var value = get(reference.state)
                    yield &value
                    set(&reference.state, value)
                    reference._stateVersion &+= 1
                } else if reference.context == nil && !reference.isSnapshot && !reference.isRemoved {
                    // Pre-anchor in-place mutation. Inside a user-written init body the
                    // `_State` value may not exist yet (a required property is still
                    // unassigned); the frame then holds this property's box, and we yield
                    // straight into it. Either way, yield directly rather than
                    // local-copy + write-back (which would COW-copy a buffer-backed value
                    // on every pre-anchor `append`). Both forms need the key path — the
                    // one place the pre-anchor path evaluates it. Trade-off: a compound
                    // pre-anchor write whose RHS reads `self` could trip Swift's
                    // exclusivity check, but RMW during init is rare. Track pre-anchor
                    // mutations so a `withDependencies` closure is seen to change a model.
                    if reference._hasMaterializedState {
                        yield &reference.state[keyPath: path()]
                    } else {
                        yield &reference._pendingBox(path()).value
                    }
                    reference._stateVersion &+= 1
                } else {
                    var value = _directRead(get, path: path)
                    yield &value
                }
                return
            }
            // The write's yield happens HERE, on a local this coroutine owns — one
            // coroutine (and one heap frame) per write instead of yielding into a second
            // `_modify` on `Context`. See `Context.DirectWriteScope`.
            let scope = context.beginDirectWrite(accessBox: accessBox)
            defer { context.closeDirectWrite(scope) }
            var value: T = get(context.reference.state)
            let oldValue = value
            yield &value
            context.endDirectWrite(scope, index: index, value: value, oldValue: oldValue, isSame: false, set: set, path: path())
        }
        nonmutating set {
            // Whole-value assignment. Distinct from `_modify` so that assigning a property
            // that has no default value in a user-written init never has to *read* it
            // first — there is nothing to read until it has been assigned.
            guard let context = _modifyContext(accessBox: accessBox, path: path()) else {
                if _isLive {
                    set(&reference.state, newValue)
                    reference._stateVersion &+= 1
                } else if reference.context == nil && !reference.isSnapshot && !reference.isRemoved {
                    reference._writeDirect(path(), newValue)
                    reference._stateVersion &+= 1
                }
                return
            }
            context.setValue(newValue, index: index, isSame: { _, _ in false }, accessBox: accessBox, get: get, set: set, path: path())
        }
    }

    @_disfavoredOverload
    public subscript<T: Equatable>(write index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> T, set set: (inout M._ModelState, T) -> Void, path path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        _read { fatalError("Use read subscript for reads") }
        nonmutating _modify {
            // A removed model reports only a write that changes the value (see below).
            guard let context = _modifyContext(accessBox: accessBox, reportRemoved: false, path: path()) else {
                if _isLive {
                    // See disfavoured generic overload for rationale.
                    var value = get(reference.state)
                    yield &value
                    set(&reference.state, value)
                    reference._stateVersion &+= 1
                } else if reference.context == nil && !reference.isSnapshot && !reference.isRemoved {
                    // Pre-anchor: direct-yield, into the construction frame while the
                    // `_State` value doesn't exist yet. See disfavoured generic overload.
                    if reference._hasMaterializedState {
                        yield &reference.state[keyPath: path()]
                    } else {
                        yield &reference._pendingBox(path()).value
                    }
                    reference._stateVersion &+= 1
                } else {
                    var value = _directRead(get, path: path)
                    let oldValue = value
                    yield &value
                    if value != oldValue, reference.isRemoved { _reportRemovedWrite(path: path()) }
                }
                return
            }
            // Caller-owned yield, see the disfavoured generic overload. `==` is applied
            // directly: no closure crosses a coroutine boundary, so no heap-boxed thunk.
            let scope = context.beginDirectWrite(accessBox: accessBox)
            defer { context.closeDirectWrite(scope) }
            var value: T = get(context.reference.state)
            let oldValue = value
            yield &value
            context.endDirectWrite(scope, index: index, value: value, oldValue: oldValue, isSame: value == oldValue, set: set, path: path())
        }
        nonmutating set {
            // See disfavoured generic overload. Writing a removed model the value it
            // already has (SwiftUI and reset code do) is not reported.
            guard let context = _modifyContext(accessBox: accessBox, reportRemoved: false, path: path()) else {
                if _isLive {
                    set(&reference.state, newValue)
                    reference._stateVersion &+= 1
                } else if reference.context == nil && !reference.isSnapshot && !reference.isRemoved {
                    reference._writeDirect(path(), newValue)
                    reference._stateVersion &+= 1
                } else if reference.isRemoved, _directRead(get, path: path) != newValue {
                    _reportRemovedWrite(path: path())
                }
                return
            }
            context.setValue(newValue, index: index, isSame: ==, accessBox: accessBox, get: get, set: set, path: path())
        }
    }

    /// Tuple (parameter-pack) properties. Same signature as the scalar overloads so the
    /// macro emits one accessor shape, but this one never CALLS `get` / `set`, nor passes
    /// them on: SILGen (Swift 6.3) crashes lowering an apply whose argument is a
    /// `(repeat each T)` value — the caller-owned yield that #64 hit, and now also the
    /// closure projection and write-back (`emitDynamicPackLoop` under `CallSite::emit`).
    /// So the tuple path keeps its key-path form end to end: the key path is evaluated up
    /// front and the write goes through `Context`'s coroutine / `setValue(_:statePath:…)`,
    /// which take the index alongside it so the observer token and `onModify` lookups are
    /// still index-keyed. Tuple properties are rare enough for the `_swift_getKeyPath`
    /// and the second coroutine frame to be fine.
    @_disfavoredOverload
    public subscript<each T: Equatable>(write index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> (repeat each T), set set: (inout M._ModelState, (repeat each T)) -> Void, path path: @autoclosure () -> WritableKeyPath<M._ModelState, (repeat each T)>) -> (repeat each T) {
        get { fatalError("Use read subscript for reads") }
        nonmutating _modify {
            let statePath = path()
            guard let context = _modifyContext(accessBox: accessBox, path: path()) else {
                if _isLive {
                    // See disfavoured generic overload for rationale.
                    var value = reference.state[keyPath: statePath]
                    yield &value
                    reference.state[keyPath: statePath] = value
                    reference._stateVersion &+= 1
                } else if reference.context == nil && !reference.isSnapshot && !reference.isRemoved {
                    // Pre-anchor: direct-yield, into the construction frame while the
                    // `_State` value doesn't exist yet. See disfavoured generic overload.
                    if reference._hasMaterializedState {
                        yield &reference.state[keyPath: statePath]
                    } else {
                        yield &reference._pendingBox(statePath).value
                    }
                    reference._stateVersion &+= 1
                } else {
                    var value = self[dynamicMember: statePath]
                    yield &value
                }
                return
            }
            yield &context[yieldingStatePath: statePath, index: index, isSame: isSame, accessBox: accessBox]
        }
        nonmutating set {
            // See disfavoured generic overload.
            let statePath = path()
            guard let context = _modifyContext(accessBox: accessBox, path: path()) else {
                if _isLive {
                    reference.state[keyPath: statePath] = newValue
                    reference._stateVersion &+= 1
                } else if reference.context == nil && !reference.isSnapshot && !reference.isRemoved {
                    reference._writeDirect(statePath, newValue)
                    reference._stateVersion &+= 1
                }
                return
            }
            context.setValue(newValue, statePath: statePath, index: index, isSame: isSame, accessBox: accessBox)
        }
    }

    public subscript<T: Model>(write index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> T, set set: (inout M._ModelState, T) -> Void, path path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        get { self[read: index, access: accessBox, get: get, path: path()] }
        nonmutating _modify {
            guard _modifyContext(accessBox: accessBox, path: path()) != nil else {
                // Pre-anchor or live: yield directly into storage, bypassing the getter.
                // Inside a user-written init body the `_State` value may not exist yet
                // (a required property is still unassigned); the construction frame then
                // holds this child's box and we yield straight into it. The local-copy +
                // write-back pattern used by the fully-anchored path isn't used here: a
                // compound write through a child `@Model` property during `init()` whose
                // RHS reads `self` — e.g. `self.child.field = self.child.foo` — can
                // therefore still trip Swift's exclusivity check, which is rare in practice.
                if _isLive || (reference.context == nil && !reference.isSnapshot && !reference.isRemoved && !reference.hasLazyContextCreator) {
                    if reference._hasMaterializedState {
                        yield &reference.state[keyPath: path()]
                    } else {
                        yield &reference._pendingBox(path()).value
                    }
                    reference._stateVersion &+= 1
                } else {
                    var value = self[read: index, access: accessBox, get: get, path: path()]
                    yield &value
                }
                return
            }
            // Anchored: read current value, yield, write back via setter to trigger proper
            // child context management (old context removal, new context anchoring). This
            // path already uses the local-copy + write-back pattern, so it is safe against
            // simultaneous-access traps from RHS expressions that read other model state.
            var value = self[read: index, access: accessBox, get: get, path: path()]
            yield &value
            self[write: index, access: accessBox, get: get, set: set, path: path()] = value
        }
        nonmutating set {
            // Pre-anchor or live: store directly without anchoring semantics.
            // _modifyContext returns nil for this case and would silently drop the write.
            if _isLive || (reference.context == nil && !reference.isSnapshot && !reference.isRemoved && !reference.hasLazyContextCreator) {
                reference._writeDirect(path(), newValue)
                return
            }
            guard let context = _modifyContext(accessBox: accessBox, path: path()) else { return }

            // Project the stored child under the hierarchy lock — a raw read here
            // is a memory-safety bug, not just a staleness one. See `_snapshotUnderLock`.
            let existingChildContext = _snapshotUnderLock(context, get).context
            guard existingChildContext !== newValue.context else {
                return
            }

            guard newValue.isInitial || newValue.context != nil else {
                reportModelUseIssue("It is not allowed to add a frozen \(modelTypeName(T.self)) model to \(modelTypeName(M.self))\(propertyLabel(path())), instead create a new instance or add an already anchored model.", .write)
                return
            }
            guard !holdsRemovedModel(newValue) else {
                reportModelUseIssue("A removed model can't be stored in \(modelTypeName(M.self))\(propertyLabel(path())), not inside a new \(modelTypeName(T.self)) either: it can't come alive again. Store a new model instead, or point at the removed one with @ModelRef.", .write)
                return
            }

            let statePath = path()
            let modelPath = M._modelStateKeyPath.appending(path: statePath)
            var callbacks: [() -> Void] = []
            // Identity is the Identifiable `.id` (the stable-identity contract shared with the
            // collection and optional/`ModelContainer` write paths): assigning a fresh instance
            // that reuses the existing child's `.id` CONTINUES that live child rather than replacing
            // it — its context, activation, tasks and state are preserved and the new instance's
            // state is ignored (to change a child, mutate it). Only a DIFFERENT `.id` is a genuine
            // replacement. For a default-`id` @Model `.id == modelID`, so this is unchanged there;
            // it only affects models with an explicit, reusable `id`.
            context.stateTransaction(index: index, isSame: {
                $0.id == $1.id
            }, accessBox: accessBox, get: get, set: set, path: statePath, modify: { child in
                var newChild = newValue
                // Tear down the old child only on a real replacement (different `.id`). For a
                // same-`.id` assignment, leaving the existing context registered lets
                // `updateContext` reuse it — continuity, matching the collection write path.
                if let childContext = child.context, child.id != newValue.id {
                    context.removeChild(childContext, at: \M.self, callbacks: &callbacks)
                }
                context.updateContext(for: &newChild, at: modelPath)
                child = newChild
            })

            for callback in callbacks {
                callback()
            }

            // Snapshot before re-activating: this runs AFTER `stateTransaction`
            // released the lock. `onActivate()` stays outside it. See `_snapshotUnderLock`.
            let childContext = _snapshotUnderLock(context, get).context
            let access = accessBox._reference?.access ?? ModelAccess.current
            if let access, access.shouldPropagateToChildren {
                usingAccess(access) {
                    _ = childContext?.onActivate()
                }
            } else {
                _ = childContext?.onActivate()
            }
        }
    }

    /// Handles `MutableCollection & ModelContainer` properties (e.g. `[Model]`, `Array<Model>`).
    /// More constrained than `subscript<T: ModelContainer>` alone, so this overload wins when
    /// both `MutableCollection` (with `Model` elements) and `ModelContainer` apply — ensuring the
    /// write path uses `updateContextForCollection` (consistent with the `visitCollection` read path
    /// that uses `\C.self`-keyed child registration).
    public subscript<C: MutableCollection & ModelContainer>(write index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> C, set set: (inout M._ModelState, C) -> Void, path path: @autoclosure () -> WritableKeyPath<M._ModelState, C>) -> C
        where C.Element: Model & Identifiable & Sendable, C.Index: Sendable, C.Element.ID: Sendable {
        get { self[read: index, access: accessBox, get: get, path: path()] }
        nonmutating set { _performCollectionSet(index: index, accessBox: accessBox, newValue: newValue, get: get, set: set, path: path()) }
    }

    /// Handles `MutableCollection` properties whose element type is `Model & Identifiable`
    /// but that do NOT conform to `ModelContainer` themselves (e.g. `IdentifiedArray`, custom
    /// sorted-array types). Not disfavored, so it beats the disfavored `ModelContainer &
    /// Identifiable` overload below when both match (e.g. `IdentifiedArray<@Model>`).
    /// When the collection is also `ModelContainer`, the more-constrained
    /// `MutableCollection & ModelContainer` overload above wins via specificity.
    public subscript<C: MutableCollection>(write index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> C, set set: (inout M._ModelState, C) -> Void, path path: @autoclosure () -> WritableKeyPath<M._ModelState, C>) -> C
        where C.Element: Model & Identifiable & Sendable, C.Index: Sendable, C.Element.ID: Sendable {
        get { self[read: index, access: accessBox, get: get, path: path()] }
        nonmutating set { _performCollectionSet(index: index, accessBox: accessBox, newValue: newValue, get: get, set: set, path: path()) }
    }

    /// Shared implementation for both `MutableCollection` write subscripts.
    private func _performCollectionSet<C: MutableCollection>(
        index: Int,
        accessBox: _ModelAccessBox,
        newValue: C,
        get: (M._ModelState) -> C,
        set: (inout M._ModelState, C) -> Void,
        path: @autoclosure () -> WritableKeyPath<M._ModelState, C>
    ) where C.Element: Model & Identifiable & Sendable, C.Index: Sendable, C.Element.ID: Sendable {
        if !_isLive && reference.context == nil && !reference.isSnapshot && !reference.isRemoved && !reference.hasLazyContextCreator {
            reference._writeDirect(path(), newValue)
            return
        }
        guard let context = _modifyContext(accessBox: accessBox, path: path()) else { return }

#if DEBUG
        _warnOnDuplicateModelIDs(newValue)
#endif

        let statePath = path()
        let modelPath = M._modelStateKeyPath.appending(path: statePath)
        var postLockCallbacks: [() -> Void] = []
        var structuralChange = false
        var changedElements: [C.Element] = []
        // `isSame` is the id-sequence comparison the reconcile pass already made — the same
        // positional `.id` check `collectionIsSame` performs — so the write walks the collection
        // once, inside the reconcile, rather than re-walking it (and boxing every element as
        // `Any`) twice more.
        context.stateTransaction(index: index, isSame: { _, _ in !structuralChange }, accessBox: accessBox, get: get, set: set, path: statePath, modify: { collection in
            var newCollection = newValue
            let prevDidReplace = threadLocals.didReplaceModelWithDestructedOrFrozenCopy
            threadLocals.didReplaceModelWithDestructedOrFrozenCopy = false
            let reconciled = context.updateContextForCollection(for: &newCollection, old: collection, at: modelPath, changed: &changedElements)
            let didReplaceModelWithDestructedOrFrozenCopy = threadLocals.didReplaceModelWithDestructedOrFrozenCopy
            threadLocals.didReplaceModelWithDestructedOrFrozenCopy = prevDidReplace

            if didReplaceModelWithDestructedOrFrozenCopy {
                reportModelUseIssue("A removed model, or a frozen snapshot of one, can't be stored in \(modelTypeName(M.self))\(propertyLabel(path())): it can't come alive again. Store a new model instead, or point at the removed one with @ModelRef.", .write)
                return
            }

            structuralChange = !reconciled.sameStructure
            collection = newCollection

            context.removeChildren(reconciled.removed, at: modelPath, callbacks: &postLockCallbacks)
        })

        for callback in postLockCallbacks {
            callback()
        }

        if structuralChange, !changedElements.isEmpty {
            // Activate the elements the reconcile registered — the only ones whose subtree
            // can hold a not-yet-activated context (see `updateContextForCollection`). The
            // rest were activated by the write that added them; `Context.onActivate` on an
            // active context is a no-op, so walking them was pure O(N) cost. Runs AFTER
            // `stateTransaction` returned, outside the lock, as before; `onActivate` never
            // resurrects a context a concurrent writer has destructed since.
            _activateChanged(changedElements, accessBox: accessBox)
        }
    }

    /// Activates the elements a collection reconcile registered, under the propagating
    /// access if any. Shared by the two collection write paths.
    private func _activateChanged<Element: ModelContainer>(_ elements: [Element], accessBox: _ModelAccessBox) {
        let access = accessBox._reference?.access ?? ModelAccess.current
        if let access, access.shouldPropagateToChildren {
            usingAccess(access) {
                for element in elements {
                    element.activate()
                }
            }
        } else {
            for element in elements {
                element.activate()
            }
        }
    }

    /// Fallback for `MutableCollection` properties whose element type is `ModelContainer & Identifiable`
    /// but that do NOT conform to `ModelContainer` themselves (e.g. `IdentifiedArray` of a
    /// `@ModelContainer` enum). Disfavored so that when a type is also `ModelContainer` the
    /// more-constrained overload wins.
    @_disfavoredOverload
    public subscript<C: MutableCollection>(write index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> C, set set: (inout M._ModelState, C) -> Void, path path: @autoclosure () -> WritableKeyPath<M._ModelState, C>) -> C
        where C.Element: ModelContainer & Identifiable & Sendable, C: Sendable, C.Index: Sendable, C.Element.ID: Sendable {
        get { self[read: index, access: accessBox, get: get, path: path()] }
        nonmutating set { _performContainerCollectionSet(index: index, accessBox: accessBox, newValue: newValue, get: get, set: set, path: path()) }
    }

    private func _performContainerCollectionSet<C: MutableCollection>(
        index: Int,
        accessBox: _ModelAccessBox,
        newValue: C,
        get: (M._ModelState) -> C,
        set: (inout M._ModelState, C) -> Void,
        path: @autoclosure () -> WritableKeyPath<M._ModelState, C>
    ) where C.Element: ModelContainer & Identifiable & Sendable, C: Sendable, C.Index: Sendable, C.Element.ID: Sendable {
        if !_isLive && reference.context == nil && !reference.isSnapshot && !reference.isRemoved && !reference.hasLazyContextCreator {
            reference._writeDirect(path(), newValue)
            return
        }
        let context: Context<M>
        if _isLive {
            guard let ctx = reference.context else {
                // Live source but no context yet — occurs during withContextAdded in Context.init
                // before setContext is called (e.g. pre-populated collection elements whose
                // modelContext is updated by visitContainerCollection). Write directly, mirroring
                // the Equatable subscript behaviour for this initialisation case.
                set(&reference.state, newValue)
                return
            }
            context = ctx
        } else {
            guard let ctx = _modifyContext(accessBox: accessBox, path: path()) else { return }
            context = ctx
        }

        let statePath = path()
        let modelPath = M._modelStateKeyPath.appending(path: statePath)
        var postLockCallbacks: [() -> Void] = []
        var structuralChange = false
        var changedElements: [C.Element] = []
        // `isSame` is the id-sequence comparison the reconcile pass made — see the
        // `_performCollectionSet` note above.
        context.stateTransaction(index: index, isSame: { _, _ in !structuralChange }, accessBox: accessBox, get: get, set: set, path: statePath, modify: { collection in
            var newCollection = newValue
            let prevDidReplace = threadLocals.didReplaceModelWithDestructedOrFrozenCopy
            threadLocals.didReplaceModelWithDestructedOrFrozenCopy = false
            let reconciled = context.updateContextForContainerCollection(for: &newCollection, old: collection, at: modelPath, changed: &changedElements)
            let didReplaceModelWithDestructedOrFrozenCopy = threadLocals.didReplaceModelWithDestructedOrFrozenCopy
            threadLocals.didReplaceModelWithDestructedOrFrozenCopy = prevDidReplace

            if didReplaceModelWithDestructedOrFrozenCopy {
                reportModelUseIssue("A removed model, or a frozen snapshot of one, can't be stored in \(modelTypeName(M.self))\(propertyLabel(path())): it can't come alive again. Store a new model instead, or point at the removed one with @ModelRef.", .write)
                return
            }

            structuralChange = !reconciled.sameStructure
            collection = newCollection

            context.removeChildren(reconciled.removed, at: modelPath, callbacks: &postLockCallbacks)
        })

        for callback in postLockCallbacks {
            callback()
        }

        if structuralChange, !changedElements.isEmpty {
            // Only the elements the reconcile registered — same rationale as the
            // `_performCollectionSet` activation above.
            _activateChanged(changedElements, accessBox: accessBox)
        }
    }

    public subscript<T: ModelContainer>(write index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> T, set set: (inout M._ModelState, T) -> Void, path path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        get { self[read: index, access: accessBox, get: get, path: path()] }
        nonmutating set {
            // Pre-anchor: store directly without anchoring semantics.
            // _modifyContext returns nil for this case and would silently drop the write.
            if !_isLive && reference.context == nil && !reference.isSnapshot && !reference.isRemoved && !reference.hasLazyContextCreator {
                reference._writeDirect(path(), newValue)
                return
            }
            // For live (_isLive == true, e.g. _modelSeed in context.transaction(at:)), route
            // through the reference's context. NSRecursiveLock makes re-entrant locking safe here.
            let context: Context<M>
            if _isLive {
                guard let ctx = reference.context else { return }
                context = ctx
            } else {
                guard let ctx = _modifyContext(accessBox: accessBox, path: path()) else { return }
                context = ctx
            }

            let statePath = path()
            let modelPath = M._modelStateKeyPath.appending(path: statePath)
            var postLockCallbacks: [() -> Void] = []
            var structuralChange = false
            context.stateTransaction(index: index, isSame: {
                containerIsSame($0, $1)
            }, accessBox: accessBox, get: get, set: set, path: statePath, modify: { container in
                // NOTE: there is intentionally NO "same IDs ⇒ store newValue and return" fast path
                // here. `containerIsSame` compares by Identifiable `.id`, which a fresh instance
                // sharing an existing domain `id` also satisfies — storing such a pre-anchor value
                // raw would leave the new child UNANCHORED (no context/observation/tasks). Always
                // run `updateContext`: for a genuine no-op write-back its per-element
                // `childFastPathLocked` fast path reuses the existing context cheaply (no onActivate
                // churn); for a same-`.id` replacement it reuses the live child's context so the
                // stored value stays anchored (continuity — matching the collection write path).
                var newContainer = newValue
                let prevDidReplace = threadLocals.didReplaceModelWithDestructedOrFrozenCopy
                threadLocals.didReplaceModelWithDestructedOrFrozenCopy = false
                let oldContexts = context.updateContext(for: &newContainer, at: modelPath)
                let didReplaceModelWithDestructedOrFrozenCopy = threadLocals.didReplaceModelWithDestructedOrFrozenCopy
                threadLocals.didReplaceModelWithDestructedOrFrozenCopy = prevDidReplace

                if didReplaceModelWithDestructedOrFrozenCopy {
                    reportModelUseIssue("A removed model, or a frozen snapshot of one, can't be stored in \(modelTypeName(M.self))\(propertyLabel(path())): it can't come alive again. Store a new model instead, or point at the removed one with @ModelRef.", .write)
                    return
                }

                structuralChange = true
                container = newContainer

                context.removeChildren(oldContexts, at: modelPath, callbacks: &postLockCallbacks)
            })

            for callback in postLockCallbacks {
                callback()
            }

            if structuralChange {
                // Snapshot before activating — this read runs after
                // `stateTransaction` released the lock. See `_snapshotUnderLock`.
                let container = _snapshotUnderLock(context, get)
                let access = accessBox._reference?.access ?? ModelAccess.current
                if let access, access.shouldPropagateToChildren {
                    usingAccess(access) {
                        container.activate()
                    }
                } else {
                    container.activate()
                }
            }
        }
    }

    // MARK: Existential subscripts

    /// Read of a tracked property whose declared type is an `any` existential (`any P`,
    /// `(any P)?`). Same as the `ModelContainer` read, with the value viewed as an
    /// `_ExistentialChild` so a `Model` it holds gets the deep access a typed child would.
    public subscript<T>(existentialRead index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> T, path path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        get {
            let tl = threadLocals
            if tl.forceDirectAccess || _isLive {
                return _directRead(get, path: path)
            }
            if tl.untrackedReads {
                if let value = reference.readUntracked(tl: tl, get: get) { return value }
                return _directRead(get, path: path)
            }
            if let live = reference.liveContextAndObserverToken(index) {
                let access = accessBox._reference?.access ?? ModelAccess.current
                let value: T = live.0.trackedRead(index, token: live.1, accessBox: accessBox, tl: tl, get: get, path: path())
                if let access, access.shouldPropagateToChildren, existentialHoldsModels(value) {
                    return _ExistentialChild(value: value).withDeepAccess(access).value
                }
                return value
            }
            return _directRead(get, path: path)
        }
    }

    /// Write of a tracked property whose declared type is an `any` existential. Mirrors the
    /// `ModelContainer` write: the new value is reconciled as an `_ExistentialChild` under the
    /// property's `Model._existentialChildPath`, the bucket the anchoring traversal registered
    /// the child in, so a replaced or cleared child is removed and a new one anchored and
    /// activated. Assigning a child with the same concrete type and `id` continues the live one.
    public subscript<T>(existentialWrite index: Int, access accessBox: _ModelAccessBox, get get: (M._ModelState) -> T, set set: (inout M._ModelState, T) -> Void, path path: @autoclosure () -> WritableKeyPath<M._ModelState, T>) -> T {
        get { self[existentialRead: index, access: accessBox, get: get, path: path()] }
        nonmutating set {
            if !_isLive && reference.context == nil && !reference.isSnapshot && !reference.isRemoved && !reference.hasLazyContextCreator {
                reference._writeDirect(path(), newValue)
                return
            }
            let context: Context<M>
            if _isLive {
                guard let ctx = reference.context else { return }
                context = ctx
            } else {
                guard let ctx = _modifyContext(accessBox: accessBox, path: path()) else { return }
                context = ctx
            }

            // Neither the stored nor the new value holds a model: a plain value write, exactly
            // as for a non-existential property.
            if !existentialHoldsModels(newValue), !existentialHoldsModels(_snapshotUnderLock(context, get)) {
                context.setValue(newValue, index: index, isSame: { _, _ in false }, accessBox: accessBox, get: get, set: set, path: path())
                return
            }

            let statePath = path()
            let childPath = M._existentialChildPath(statePath)
            var postLockCallbacks: [() -> Void] = []
            var structuralChange = false
            var registered: [AnyContext] = []
            context.stateTransaction(index: index, isSame: {
                existentialChildIsSame($0, $1)
            }, accessBox: accessBox, get: get, set: set, path: statePath, modify: { value in
                var newChild = _ExistentialChild(value: newValue)
                let prevDidReplace = threadLocals.didReplaceModelWithDestructedOrFrozenCopy
                threadLocals.didReplaceModelWithDestructedOrFrozenCopy = false
                let prevCollector = context.registeredChildrenCollector
                context.registeredChildrenCollector = []
                let oldContexts = context.updateContext(for: &newChild, at: childPath)
                registered = context.registeredChildrenCollector ?? []
                context.registeredChildrenCollector = prevCollector
                let didReplaceModelWithDestructedOrFrozenCopy = threadLocals.didReplaceModelWithDestructedOrFrozenCopy
                threadLocals.didReplaceModelWithDestructedOrFrozenCopy = prevDidReplace

                if didReplaceModelWithDestructedOrFrozenCopy {
                    reportModelUseIssue("A removed model, or a frozen snapshot of one, can't be stored in \(modelTypeName(M.self))\(propertyLabel(path())): it can't come alive again. Store a new model instead, or point at the removed one with @ModelRef.", .write)
                    return
                }

                structuralChange = true
                value = newChild.value

                context.removeChildren(oldContexts, at: childPath, callbacks: &postLockCallbacks)
            })

            for callback in postLockCallbacks {
                callback()
            }

            if structuralChange, !registered.isEmpty {
                // Activate only the children the reconcile registered (each activates its own
                // descendants), as the typed collection write does with its changed elements.
                let access = accessBox._reference?.access ?? ModelAccess.current
                if let access, access.shouldPropagateToChildren {
                    usingAccess(access) {
                        for child in registered { _ = child.onActivate() }
                    }
                } else {
                    for child in registered { _ = child.onActivate() }
                }
            }
        }
    }
}

// MARK: - _PendingStack (thread-local, type-erased)

/// Thread-local stack of `PendingStorage` frames — one frame per in-flight `@Model`
/// construction.
///
/// Init accessors call `store`/`storeFirst`, which accumulate values into the current
/// construction's frame; the construction's single pop (`_threadLocalStoreAndPop`'s or
/// `_popFromThreadLocal`'s `popOrCreate`) collects them. Nested constructions (models
/// built while another model's frame is open) must get their OWN frame — merging by
/// `State` type alone would bleed values, steal the outer frame's `pendingID`, and make
/// the outer construction re-evaluate default expressions it had already evaluated
/// (observable with impure defaults like `UUID()`; see
/// `PendingConstructionBoundaryTests`).
///
/// Different-type nesting is trivially bounded by the top-of-stack type check. For
/// SAME-type nesting there is no explicit begin-of-init hook to push a boundary marker
/// (user-property default expressions evaluate before any macro-insertable member's
/// default), but none is needed — two local rules are sufficient:
///
///  1. **`storeFirst` always opens a new frame.** Index 0's accessor is always the
///     first store of its construction: accessors fire either from the compiler-
///     synthesized memberwise init (declaration order) or from prologue default-value
///     evaluation in a user-written init (also declaration order; defaults fire even
///     for properties the init body assigns — body assignments are setter calls, not
///     accessor calls).
///  2. **A keypath collision opens a new frame.** Within one construction each
///     property's accessor fires at most once, so a middle/last store whose keypath
///     the top frame already holds can only be the start of a nested same-type
///     construction.
///
/// Together these are complete for same-type nesting: the same model type always fires
/// the same defaulted-property sequence, so a nested construction's first store is
/// either index 0 (rule 1) or collides with the outer frame's copy of that same
/// defaulted keypath (rule 2). A same-type model with NO defaulted properties never
/// opens a frame at all (its pop just builds from placeholders), so it cannot be
/// interfered with. These orderings are pinned by `PendingConstructionBoundaryTests`.
enum _PendingStack {
    /// Opens a NEW pending frame seeded with the first property's value (rule 1 above).
    static func storeFirst<State, V>(_ path: WritableKeyPath<State, V>, _ value: V) {
        let pending = PendingStorage<State>()
        pending.store(path, value)
        threadLocals.pendingStack.append(pending)
    }

    /// Stores a value into the current construction's frame: merges into the top frame
    /// when it matches this `State` type and doesn't already hold this keypath;
    /// otherwise (empty stack, different-type top, or keypath collision — rule 2 above)
    /// opens a new frame.
    static func store<State, V>(_ path: WritableKeyPath<State, V>, _ value: V) {
        let box = threadLocals.pendingStack
        if let top = box.last as? PendingStorage<State>, !top.contains(path) {
            top.store(path, value)
        } else {
            let pending = PendingStorage<State>()
            pending.store(path, value)
            box.append(pending)
        }
    }

    /// Pops the top pending storage for this `State` type, or creates an empty one
    /// if the stack is empty (all properties used their defaults).
    static func popOrCreate<State>(_: State.Type) -> PendingStorage<State> {
        let box = threadLocals.pendingStack
        if box.isEmpty {
            return PendingStorage<State>()
        }
        let top = box.removeLast()
        guard let pending = top as? PendingStorage<State> else {
            // Stack has entries but top is a different type — this happens when
            // _$modelSource's default ._popFromThreadLocal() fires in a user-written
            // init while a parent model's pending storage is on the stack.
            // Push the parent's entry back and return an empty PendingStorage.
            box.append(top)
            return PendingStorage<State>()
        }
        return pending
    }
}

final class _PendingStackBox: @unchecked Sendable {
    var stack: [AnyObject] = []

    var last: AnyObject? { stack.last }
    var isEmpty: Bool { stack.isEmpty }
    func append(_ obj: AnyObject) { stack.append(obj) }
    @discardableResult func removeLast() -> AnyObject { stack.removeLast() }
}
