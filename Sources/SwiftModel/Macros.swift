import Dependencies
@_exported import Observation

/// Transforms a struct into a SwiftModel model.
///
/// Apply `@Model` to a `struct` to make it a fully-featured SwiftModel model. The macro:
///
/// - Synthesizes `@Observable`-compatible property storage and change tracking.
/// - Generates `Model`, `Identifiable`, `Sendable`, and `CustomStringConvertible` conformances.
/// - Adds a `node` property (`ModelNode<Self>`) for accessing the model's lifecycle APIs
///   (`onActivate`, `task`, `forEach`, `send`, `onCancel`, etc.).
///
/// ```swift
/// @Model
/// struct CounterModel {
///     var count = 0
///
///     func onActivate() {
///         // Called when the model enters the hierarchy.
///     }
/// }
/// ```
///
/// Properties are observable by default. Store child models directly as properties: they are
/// managed as part of the model hierarchy, owned by the property that holds them. To point at a
/// model owned elsewhere without owning it, mark the property `@ModelRef`.
///
/// ## Identity
///
/// The macro generates an `id: ModelID` property for `Identifiable` conformance. If you declare
/// your own `id` property, the macro honours it and does **not** generate a `ModelID`-based one:
///
/// ```swift
/// @Model struct TodoModel {
///     let id: Int       // used as the Identifiable.id
///     var title: String
/// }
/// ```
///
/// See ``Model`` for full details on model identity.
@attached(extension, conformances: Model, Sendable, Identifiable, CustomReflectable, CustomStringConvertible, CustomDebugStringConvertible, names: named(customMirror), named(description), named(debugDescription))
@attached(member, names: named(_$modelContext), named(_$modelAccess), named(_$modelSource), named(_makeState), named(_context), named(_updateContext), named(node), named(isEqual), named(visit), named(==), named(_State), named(_ModelState), arbitrary)
@attached(memberAttribute)
public macro Model() = #externalMacro(module: "SwiftModelMacros", type: "ModelMacro")

/// Transforms a struct or enum into a `ModelContainer` — a type that holds `@Model`-typed children.
///
/// Apply `@ModelContainer` to a non-model type (e.g. an `Optional`, `Array`, or a custom wrapper)
/// when you want SwiftModel to traverse its children during hierarchy operations. The macro
/// synthesizes the `visit(_:)` method required by the `ModelContainer` protocol.
///
/// In practice you rarely need this macro directly: `Optional<M>` and `Array<M>` already conform
/// to `ModelContainer` for any `@Model` type `M`. Use `@ModelContainer` only when creating your
/// own container types.
@attached(extension, conformances: ModelContainer, Equatable, Hashable, Identifiable, names: named(visit), named(==), named(hash), named(id))
@attached(member, names: named(==), named(hash), named(id))
public macro ModelContainer() = #externalMacro(module: "SwiftModelMacros", type: "ModelContainerMacro")

/// Internal macro applied by `@Model` to tracked (observable) properties.
///
/// Position-aware: the `index` and `count` parameters determine which stored property
/// the init accessor `initializes:` — enabling the compiler-synthesized memberwise init
/// (visible to `#Preview`) instead of a macro-generated explicit init.
///
/// - **Only** (`count == 1`): `initializes: _$modelAccess, _$modelSource`
/// - **First** (`index == 0`): `initializes: _$modelAccess`
/// - **Middle** (`0 < index < count-1`): `initializes: _$privateN` + Void peer
/// - **Last** (`index == count-1`): `initializes: _$modelSource`
///
/// > Warning: Do not apply this macro directly. It is an implementation detail of `@Model`.
@attached(accessor, names: named(init), named(get), named(set))
@attached(peer, names: arbitrary)
public macro _ModelTracked(_ index: Int, count: Int) = #externalMacro(module: "SwiftModelMacros", type: "ModelTrackedMacro")

/// Declares a property that references a model owned elsewhere: it never anchors the model,
/// never keeps it alive and never changes its place in the hierarchy. See ``ModelRef``.
///
/// ```swift
/// @Model struct HoverState {
///     @ModelRef var hovered: (any EditableItem)?
/// }
/// ```
///
/// Works in `@Model` types (the property stays observed) and in plain structs (plain storage).
/// `$hovered` is the ``ModelRef`` itself, for ``ModelRef/alive`` and ``ModelRef/ifAlive(_:)``.
@attached(accessor, names: named(init), named(get), named(set))
@attached(peer, names: prefixed(_), prefixed(`$`))
public macro ModelRef() = #externalMacro(module: "SwiftModelMacros", type: "ModelRefMacro")

/// Caches a computed property's value with `node.memoize`, keyed by the property.
///
/// ```swift
/// @Model struct ItemList {
///     var items: [Item]
///     var query = ""
///
///     @Memoized var filtered: [Item] {
///         items.filter { $0.matches(query) }
///     }
/// }
/// ```
///
/// The body runs on first read and again on the next read after a model property it read
/// has changed, as for ``ModelNode/memoize(for:debug:produce:)``. Observers of the property
/// (a view, `Observed`, another memoized property) update when its value changes; for an
/// `Equatable` type, only when the new value differs.
///
/// The key is the property's name, so two memoized properties never share a cache, and a
/// `node.memoize(for:)` call never shares one with a memoized property. For a value that
/// depends on arguments, or to memoize part of a function, call `node.memoize(for:)` with a key you build yourself.
///
/// It can also be written on the getter: `var filtered: [Item] { @Memoized get { … } }`.
///
/// `@Memoized(debug: .triggers())` passes debug options to `memoize`, to print what
/// made the value recompute. See ``DebugOptions``. The argument can't use the model's own
/// members (`self`), as a macro argument is checked outside any instance.
///
/// Requires Swift 6.4 or later: earlier compilers can't attach a body macro to a
/// property or getter. Use `node.memoize(for:)` there.
@attached(body)
public macro Memoized(debug: DebugOptions? = nil) = #externalMacro(module: "SwiftModelMacros", type: "MemoizedMacro")

/// The cache key `@Memoized` passes to `memoize(for:)`: the property's name. A distinct
/// type, so it never equals a key passed to `memoize(for:)` directly. Not for direct use.
public struct _MemoizedKey: Hashable, Sendable, CustomStringConvertible {
    let name: String

    public init(_ name: String) {
        self.name = name
    }

    public var description: String { name }
}

/// Internal macro applied by `@Model` to ignored (non-observable) properties.
///
/// > Warning: Do not apply this macro directly. It is an implementation detail of `@Model`.
@attached(accessor, names: named(willSet))
public macro _ModelIgnored() = #externalMacro(module: "SwiftModelMacros", type: "ModelIgnoredMacro")

/// Exposes a `swift-dependencies` dependency as a computed property on a model.
///
/// Apply `@ModelDependency` to a variable declaration to automatically resolve its value from the
/// model's dependency container rather than from a global `@Dependency`. This ensures the
/// dependency respects any overrides injected via `withAnchor { }` or `withDependencies { }`:
///
/// ```swift
/// @Model
/// struct FeatureModel {
///     @ModelDependency var apiClient: APIClient
///
///     func onActivate() {
///         node.task {
///             let data = try await apiClient.fetch()
///             // ...
///         }
///     }
/// }
/// ```
///
/// You can also look up a dependency by key path, mirroring SwiftUI's `@Environment(\.keyPath)` syntax.
/// Use this form when the type alone does not uniquely identify the dependency, or simply as a more
/// explicit alternative:
///
/// ```swift
/// @Model
/// struct TimerModel {
///     @ModelDependency(\.continuousClock) var clock: any Clock<Duration>
/// }
/// ```
@attached(accessor, names: named(get))
public macro ModelDependency() = #externalMacro(module: "SwiftModelMacros", type: "ModelDependencyMacro")

/// Key-path variant of ``ModelDependency()``.
///
/// Resolves the dependency identified by `keyPath` from the model's dependency container.
/// Equivalent to `@ModelDependency` when the property type alone identifies the dependency,
/// but necessary when the property type is a protocol or abstract type (e.g. `any Clock<Duration>`)
/// that has no `DependencyKey` conformance of its own.
@attached(accessor, names: named(get))
public macro ModelDependency<V>(_ keyPath: KeyPath<DependencyValues, V>) = #externalMacro(module: "SwiftModelMacros", type: "ModelDependencyMacro")

/// Excludes a stored property of a `@Model` from framework systems that would otherwise
/// treat every change to it as significant.
///
/// ```swift
/// @Model struct Player {
///     var position = 0
///     @ModelExcluded var scenarioLog: [String] = []                  // every system
///     @ModelExcluded(.exhaustivity) var generation = 0               // tests only
///     @ModelExcluded(.undo, .modifications) var scrollOffset = 0.0   // these two
/// }
/// ```
///
/// - A bare `@ModelExcluded` excludes the property from **every** system, **including
///   systems added in later releases**. Name the systems (`.exhaustivity`, `.undo`,
///   `.modifications`) to opt out of only those.
/// - `.exhaustivity`: an unasserted write is never reported by an exhaustion check, at any
///   exhaustivity, including `.transitions`. `expect { model.scenarioLog.count == 2 }` still
///   works. The exhaustivity audit (`SWIFT_MODEL_EXHAUSTIVITY=audit`) still logs the write,
///   marked `"excluded": "attribute"`.
/// - `.undo`: `trackUndo()` does not record the property.
/// - `.modifications`: `observeModifications()` does not fire for it.
///
/// Observation (SwiftUI, `Observed`, `onChange`) and `memoize` are never affected. A test can
/// override the exhaustivity decision with `excluding:` / `including:` (see the Testing guide).
///
/// Use it for values a test can't or shouldn't predict and that no user-visible behaviour
/// depends on: logs, counters, timestamps, caches. Don't use it to silence a real
/// consequence of an action. See the Testing guide.
///
/// Only valid on a stored `var` of a `@Model` struct; not with `@ModelRef` or
/// `@ModelDependency`. It has no effect on a model- or container-typed property (their
/// children are always tracked). On a `private` property it only warns, as private
/// properties are already exempt from exhaustivity.
@attached(peer)
public macro ModelExcluded(_ exclusions: ModelExclusion...) = #externalMacro(module: "SwiftModelMacros", type: "ModelExcludedMacro")

/// Provides the value of a computed environment key from this property, to the model and
/// all its descendants.
///
/// ```swift
/// extension EnvironmentKeys {
///     var widthPerTime: ComputedEnvironment<Double> { .init(defaultValue: 1) }
/// }
///
/// @Model struct EditorModel {
///     @Provides(\.widthPerTime) var widthPerTime = 10.0
///     @Provides(\.fieldDuration) var fieldDuration: Double { fieldEnd - fieldStart }
/// }
/// ```
///
/// A descendant's `node.environment.widthPerTime` evaluates the property on the nearest
/// model that provides the key, so it is never a stale copy, and it depends on the property
/// like any other read. See ``ComputedEnvironment``.
///
/// Works on stored and computed instance properties of a `@Model` struct, including private
/// ones. The property's type must match the key's value type.
@attached(peer)
public macro Provides<V>(_ key: KeyPath<EnvironmentKeys, ComputedEnvironment<V>>) = #externalMacro(module: "SwiftModelMacros", type: "ProvidesMacro")
