import Foundation

extension ModelContainer {
    func visit<V: _ModelVisitor>(with visitor: inout V, includeSelf: Bool) where V.State == Self {
        var containerVisitor = _ContainerVisitor<V>(modelVisitor: visitor)
        if includeSelf {
            containerVisitor.visitDynamically(with: self, at: \.self)
        } else {
            visit(with: &containerVisitor)
        }
        visitor = containerVisitor.modelVisitor
    }

    var frozenCopy: Self {
        frozenCopy(buildKey: FrozenBuildKey.next())
    }

    /// A frozen copy that `TestAccess` keeps as its record of the last state and updates
    /// in place (`_writeToFrozenState`). It must never be handed out: every other frozen
    /// copy is immutable once built.
    var mirrorCopy: Self {
        frozenCopy(buildKey: FrozenBuildKey.mirror)
    }

    private func frozenCopy(buildKey: UInt64) -> Self {
        // The visitor transforms a parent before its children, then writes each frozen child
        // back into the parent — which is by then a frozen copy, whose setters drop writes
        // other than its own build's. Without that exception every child kept its source
        // `Reference`, so a "deep" frozen copy shared all non-root nodes with its source.
        threadLocals.withValue(true, at: \.isApplyingSnapshot) {
            threadLocals.withValue(buildKey, at: \.frozenBuildKey) {
                transformModel(with: FrozenCopyTransformer())
            }
        }
    }

    var initialCopy: Self {
        transformModel(with: MakeInitialTransformer())
    }

    /// A model of its own, with the initial state of this one. Never the same identity: one tree
    /// can hold several copies of a default, each with its own overrides.
    var initialDependencyCopy: Self {
        transformModel(with: RenewTransformer(keepsRemovedIdentity: false))
    }

    /// Gives the models this one holds, at every level, their initial state and a Reference of
    /// their own. The initial state of a model that was anchored before holds the children of
    /// that time, which are removed, or in another tree when it is in use there too.
    mutating func renewChildren() {
        var visitor = ModelTransformerVisitor(root: self, path: \.self, transformer: RenewTransformer(keepsRemovedIdentity: true))
        visit(with: &visitor, includeSelf: false)
        self = visitor.root
    }

    func reduceValue<Reducer: ValueReducer>(with reducer: Reducer.Type, initialValue: Reducer.Value) -> Reducer.Value {
        var visitor = ReduceValueVisitor(root: self, path: \.self, reducer: reducer, value: initialValue)
        visit(with: &visitor, includeSelf: true)
        return visitor.value
    }

    func transformModel<Transformer: ModelTransformer>(with transformer: Transformer) -> Self {
        var visitor = ModelTransformerVisitor(root: self, path: \.self, transformer: transformer)
        visit(with: &visitor, includeSelf: true)
        return visitor.root
    }

    var isAllInitial: Bool {
        reduceValue(with: InitialReducer.self, initialValue: true)
    }

    func withDeepAccess(_ access: ModelAccess?) -> Self {
        transformModel(with: WithAccessTransformer(access: access))
    }
}

private struct MakeInitialTransformer: ModelTransformer {
    func transform<M: Model>(_ model: inout M) -> Void {
        let src = model.modelContext._source
        if src._isLive {
            // Already a live/internal direct-access copy — no change needed.
            return
        }
        let ref = src.reference
        if ref.isSnapshot || ref.context != nil {
            // Snapshot or anchored model: copy state into a fresh Reference so the copy is
            // independent of the original — the original's state is zeroed after TTL,
            // which would otherwise corrupt any undo baseline that shares the same Reference.
            // Read under the lock that guards the state, as `makeFrozen` does: undo copies live
            // children while other threads write them.
            guard let state = ref.withHierarchyLockIfLive({ ref._stateCleared ? nil : ref.state }) else { return }
            let newRef = Context<M>.Reference(modelID: ref.modelID, state: state)
            var mc = model.modelContext
            mc._source = _ModelSourceBox(reference: newRef)
            model.modelContext = mc
        } else {
            // Pre-anchor model: transition to live so internal reads bypass context routing.
            // All pre-anchor copies share the same Reference. After Context.init calls setContext,
            // those copies automatically route to the context via ref._context.
            var mc = model.modelContext
            mc._source._transitionToLive()
            model.modelContext = mc
        }
    }
}

private struct RenewTransformer: ModelTransformer {
    let keepsRemovedIdentity: Bool

    func transform<M: Model>(_ model: inout M) -> Void {
        // Takes no tree's lock: this runs while a dependency is resolved, with this tree's lock
        // held, and the model can be live in another tree doing the same with ours (a deadlock
        // seen on CI, 2026-09-07). The initial state is guarded by the Reference's own lock.
        let reference = model.modelContext._source.reference
        if reference.context != nil, model.modelSetup == nil {
            model.modelContext.access = nil
        }
        model.modelContext.setReference(reference.renewed(keepsRemovedIdentity: keepsRemovedIdentity))
    }
}

private struct FrozenCopyTransformer: ModelTransformer {
    func transform<M: Model>(_ model: inout M) -> Void {
        model = model.shallowCopy.noAccess
        model.modelContext.makeFrozen(id: model.modelID)
    }
}

private struct WithAccessTransformer: ModelTransformer {
    let access: ModelAccess?
    func transform<M: Model>(_ model: inout M) -> Void {
        model.modelContext.access = access
    }
}

private struct InitialReducer: ValueReducer {
    static func reduce<M: Model>(value: inout Bool, model: M) -> Void {
        value = value && model.isInitial
    }
}

func copy<T>(_ value: T, shouldFreeze: Bool) -> T {
    if shouldFreeze, let models = value as? any ModelContainer {
        return models.frozenCopy as! T
    } else {
        return value
    }
}

func frozenCopy<T>(_ value: T) -> T {
    copy(value, shouldFreeze: true)
}

/// `mirrorCopy` of the models in `value`, or `value` itself when it holds none.
func mirrorCopy<T>(_ value: T) -> T {
    if let models = value as? any ModelContainer {
        return models.mirrorCopy as! T
    }
    return value
}

/// Identifies one frozen copy's build (see `Reference.acceptsSnapshotWrite`). Keys are
/// never reused, so a write after the build ends matches no frozen copy.
enum FrozenBuildKey {
    /// The key of `TestAccess`'s mirror, the one frozen copy that stays writable.
    static let mirror = UInt64.max

    static func next() -> UInt64 {
        counter.withValueInPlace { value in
            value &+= 1
            return value
        }
    }

    private static let counter = LockedValue<UInt64>(0)
}

struct ContainerCursor<ID: Hashable, Root, Value>: Hashable, @unchecked Sendable {
    // The id is boxed so this struct's layout doesn't depend on `ID`. The cursor is a key path
    // subscript index (`\C.[cursor:]`) formed in generic code, and the Swift compiler misreads
    // such an index when it is aligned beyond a pointer (e.g. a `UInt64` id on wasm32).
    // See `OverAlignedKeyPathIndexTests`.
    private let idBox: IDBox
    let get: @Sendable (Root) -> Value
    let set: @Sendable (inout Root, Value) -> Void

    private final class IDBox {
        let id: ID
        init(_ id: ID) { self.id = id }
    }

    init(id: ID, get: @escaping @Sendable (Root) -> Value, set: @escaping @Sendable (inout Root, Value) -> Void) {
        self.idBox = IDBox(id)
        self.get = get
        self.set = set
    }

    var id: ID { idBox.id }

    static func == (lhs: ContainerCursor, rhs: ContainerCursor) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

extension ModelContainer {
    subscript<ID: Hashable, Value>(cursor cursor: ContainerCursor<ID, Self, Value>) -> Value {
        get {
            threadLocals.withForceDirectAccess {
                cursor.get(self)
            }
        }
        set {
            threadLocals.withForceDirectAccess {
                cursor.set(&self, newValue)
            }
        }
    }
}

/// Cursor subscript for `MutableCollection` types that do not conform to `ModelContainer`.
///
/// Enables cursor-keyed `WritableKeyPath` construction (`\C.[cursor: cursor]`) for
/// non-`ModelContainer` MutableCollections — e.g. `IdentifiedArray<Path>` where `Path` is
/// a `@ModelContainer` enum. Used internally by `visitContainerCollection` and
/// `updateContextForContainerCollection` to build per-element paths without requiring the
/// collection itself to be a `ModelContainer`.
///
/// `@_disfavoredOverload` ensures that for types satisfying both this extension and
/// `ModelContainer` (e.g. `Array<Path>`), the `ModelContainer.subscript(cursor:)` wins.
extension MutableCollection where Self: Sendable, Element: Identifiable & Sendable, Index: Sendable, Element.ID: Sendable {
    @_disfavoredOverload
    subscript<ID: Hashable, Value>(cursor cursor: ContainerCursor<ID, Self, Value>) -> Value {
        get {
            threadLocals.withForceDirectAccess {
                cursor.get(self)
            }
        }
        set {
            threadLocals.withForceDirectAccess {
                cursor.set(&self, newValue)
            }
        }
    }
}

struct CaseAndID<ID: Hashable>: Hashable {
    var caseName: String
    var id: ID
}

func anyHashable(from value: Any) -> AnyHashable {
    (value as? any Identifiable)?.anyHashable ?? AnyHashable(ObjectIdentifier(Any.self))
}

extension Identifiable {
    var anyHashable: AnyHashable { AnyHashable(id) }
}

protocol OptionalModel { }

extension Optional: OptionalModel where Wrapped: Model {}

