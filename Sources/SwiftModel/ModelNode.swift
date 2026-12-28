import Foundation
import Dependencies

/// The implementation interface for a model, providing access to async tasks, events,
/// cancellations, dependencies, and memoization.
///
/// `ModelNode` is the *implementor's* tool. It is available via the `node` property that the
/// `@Model` macro generates on every model, and is intended to be used from within the model's
/// own implementation — in `onActivate()`, in methods, and in extensions of the model type.
///
/// ## Why `node` exists
///
/// Rather than placing all runtime APIs directly on the model type, SwiftModel separates them
/// onto `node` for two reasons:
///
/// **Namespace clarity** — `self.count` is model state. `node.task { }` is runtime wiring.
/// The `node.` prefix makes it immediately clear when you are setting up async behavior versus
/// reading or writing data.
///
/// **Dependency access via dynamic member lookup** — Dependencies are accessed as
/// `node.myDependency` rather than `self.myDependency`, which avoids polluting the model's
/// property namespace and makes it clear the value comes from the dependency system rather
/// than the model's own state.
///
/// ## Implementor vs. consumer
///
/// `node` is public so it can be used freely in multi-file model implementations and generic
/// extensions. However, it is intended for use by the *model implementor*, not by *consumers*
/// of a model.
///
/// A consumer (a view, a parent model, a test) should interact with a model through the
/// properties and methods the model explicitly exposes. Using `node` from outside the model's
/// own implementation — to start tasks on its behalf, send events in its name, or manage its
/// cancellations — bypasses the model's intended API boundary.
///
/// There is no hard enforcement of this: Swift's access control cannot express
/// "accessible to implementors regardless of file, but not to consumers." The convention is
/// enforced by code review and understanding of the design, not by the compiler.
///
/// ## Typical usage
///
/// ```swift
/// @Model struct TimerModel {
///     var elapsed = 0
///
///     func onActivate() {
///         // Start a task tied to the model's lifetime
///         node.forEach(node.continuousClock.timer(interval: .seconds(1))) { _ in
///             elapsed += 1
///         }
///     }
///
///     func reset() {
///         // Batch mutations into a single notification
///         node.transaction {
///             elapsed = 0
///         }
///     }
/// }
/// ```
@dynamicMemberLookup
public struct ModelNode<M: Model> {
    @usableFromInline internal let _$modelContext: _ModelContext<M>
    /// The model that created this node, if captured at construction time (e.g. via `self.node`).
    /// Used to provide the correct sender model for `send()` without going through `context.model`.
    @usableFromInline internal let _model: M?

    @_documentation(visibility: internal)
    @inlinable public init(_$modelContext: _ModelContext<M>) {
        self._$modelContext = _$modelContext
        self._model = nil
    }

    internal init(_$modelContext: _ModelContext<M>, model: M) {
        self._$modelContext = _$modelContext
        self._model = model
    }
}

extension ModelNode: @unchecked Sendable {}

public extension ModelNode {
    /// Typed access to this node's local (node-private) storage via `@dynamicMemberLookup`.
    ///
    /// Properties declared as extensions on `LocalKeys` are accessible as
    /// `node.local.myKey` (read) and `node.local.myKey = value` (write).
    /// The value is private to this node — no other node in the hierarchy sees it.
    ///
    /// ```swift
    /// extension LocalKeys {
    ///     var isEditing: LocalStorage<Bool> { .init(defaultValue: false) }
    /// }
    ///
    /// // Inside the model:
    /// node.local.isEditing = true
    /// let editing = node.local.isEditing  // true
    /// ```
    var local: LocalValues {
        LocalValues(context: _context, access: _$modelContext.activeAccess)
    }

    /// Removes a previously stored local value from this node, resetting it to `defaultValue`.
    ///
    /// Fires observation notifications so any active observers re-evaluate.
    ///
    /// - Parameter key: A key path on `LocalKeys` identifying the storage entry to remove.
    func removeLocal<V>(_ key: KeyPath<LocalKeys, LocalStorage<V>>) {
        let storage = LocalKeys()[keyPath: key]
        _context?.removeEnvironmentValue(for: storage.storage)
    }

    /// Typed access to this node's top-down propagating storage via `@dynamicMemberLookup`.
    ///
    /// Properties declared as extensions on `EnvironmentKeys` are accessible as
    /// `node.environment.myKey` (read) and `node.environment.myKey = value` (write).
    ///
    /// Writes store the value on this node and make it visible to all descendants.
    /// Reads walk up the hierarchy to the nearest ancestor that has set the value,
    /// returning the storage's `defaultValue` if no ancestor has set it.
    ///
    /// ```swift
    /// extension EnvironmentKeys {
    ///     var theme: EnvironmentStorage<ColorScheme> {
    ///         .init(defaultValue: .light)
    ///     }
    /// }
    ///
    /// // Parent sets the theme:
    /// parentNode.environment.theme = .dark
    ///
    /// // Child reads it (returns .dark — inherited from parent):
    /// let current = childNode.environment.theme
    ///
    /// // Child overrides locally:
    /// childNode.environment.theme = .light
    /// // Now childNode and its descendants see .light; others still see .dark
    /// ```
    var environment: EnvironmentContext {
        EnvironmentContext(context: _context, access: _$modelContext.activeAccess)
    }

    /// Removes a previously stored environment value from this node.
    ///
    /// After removal this node will inherit the value from the nearest ancestor that has set it,
    /// or return the storage's `defaultValue` if no ancestor has set it.
    ///
    /// Fires observation notifications so any active observers re-evaluate.
    ///
    /// - Parameter key: A key path on `EnvironmentKeys` identifying the storage entry to remove.
    func removeEnvironment<V>(_ key: KeyPath<EnvironmentKeys, EnvironmentStorage<V>>) {
        let storage = EnvironmentKeys()[keyPath: key]
        _context?.removeEnvironmentValue(for: storage.storage)
    }

    /// Typed access to per-node preference storage via `@dynamicMemberLookup`.
    ///
    /// Preferences aggregate **bottom-up**: each node writes its own contribution and any ancestor
    /// reads the combined aggregate of all contributions in its subtree.
    ///
    /// ```swift
    /// extension PreferenceKeys {
    ///     var totalCount: PreferenceStorage<Int> {
    ///         .init(defaultValue: 0) { $0 += $1 }
    ///     }
    /// }
    ///
    /// // Each child sets its contribution:
    /// childNode.setPreference(\.totalCount, 3)
    ///
    /// // The parent reads the sum of all contributions:
    /// let total = parentNode.preference.totalCount  // 3 + contributions from other descendants
    /// ```
    var preference: PreferenceValues {
        PreferenceValues(context: _context, access: _$modelContext.activeAccess)
    }

    /// Sets this node's contribution for a preference key.
    ///
    /// Ancestors that read the key through `node.preference` see the aggregate of their
    /// subtree's contributions, this one included. Reading `node.preference` on this node
    /// returns that aggregate too, not the value written here.
    ///
    /// ```swift
    /// node.setPreference(\.badgeCount, 3)
    /// ```
    ///
    /// - Parameters:
    ///   - key: A key path on `PreferenceKeys` identifying the preference.
    ///   - value: This node's contribution.
    func setPreference<V>(_ key: KeyPath<PreferenceKeys, PreferenceStorage<V>>, _ value: V) {
        setPreference(PreferenceKeys()[keyPath: key], value)
    }

    /// Sets this node's contribution for a preference storage descriptor.
    ///
    /// Same as the key-path form of `setPreference`, for a
    /// `PreferenceStorage` value that isn't declared on `PreferenceKeys`.
    func setPreference<V>(_ storage: PreferenceStorage<V>, _ value: V) {
        guard let context = _context else { return }
        usingActiveAccess(_$modelContext.activeAccess) { context[preference: storage] = value }
    }

    /// Removes this node's contribution for a preference key.
    ///
    /// After removal this node no longer contributes to the aggregate. Ancestor observers
    /// that read the aggregate will re-evaluate.
    ///
    /// - Parameter key: A key path on `PreferenceKeys` identifying the contribution to remove.
    func removePreference<V>(_ key: KeyPath<PreferenceKeys, PreferenceStorage<V>>) {
        let storage = PreferenceKeys()[keyPath: key]
        _context?.removePreferenceContribution(for: storage)
    }
}

public extension ModelNode {
    /// Returns a `Mirror` for `model`, used by `CustomReflectable` conformance generated by the `@Model` macro.
    func mirror(of model: M, children: [(String, Any)]) -> Mirror {
        _$modelContext.mirror(of: model, children: children)
    }

    /// Returns the debug description for `model`, used by `CustomStringConvertible` conformance generated by the `@Model` macro.
    func description(of model: M) -> String {
        _$modelContext.description(of: model)
    }
}

public extension ModelNode {
    /// Runs `callback` as one atomic step: other threads see none or all of its writes, and
    /// observers are notified once, after it ends. There is no rollback.
    ///
    /// ```swift
    /// model.node.transaction {
    ///     for item in items {
    ///         model.add(item)   // observers see one change, not one per item
    ///     }
    /// }
    /// ```
    ///
    /// Nested transactions join the outermost one, and observers are notified when it ends.
    ///
    /// It holds the model tree's lock for the whole closure, so reads and writes on other
    /// threads, anywhere in the tree, wait until it ends. That includes SwiftUI view bodies on
    /// the main thread, so keep it short and do slow work before it:
    ///
    /// ```swift
    /// let data = await fetchData()
    /// model.node.transaction {
    ///     model.data = data
    /// }
    /// ```
    ///
    /// Use it for writes that must stay consistent, and to derive a value from current state
    /// and write it back, where no other write can land in between:
    ///
    /// ```swift
    /// model.node.transaction {
    ///     model.value = derive(from: model.value)
    /// }
    /// ```
    ///
    /// - Parameter callback: The reads and writes to run atomically.
    /// - Returns: The value returned by `callback`.
    func transaction<T>(_ callback: () -> T) -> T {
        if let context = _context {
            return threadLocals.withValue(true, at: \.isInTransactionCallback) {
                // Use the same writeLockHolder chain that `stateTransaction`
                // uses for nested property writes — see the comment block in
                // `Context.transaction(writeLockHolder:_:)`.
                // The trailing `fallbackTestAccess` matches the nested writes: a write
                // whose chain resolves nothing else falls back to the tree's tester
                // and takes its lock, so this transaction must take it first. Without
                // it, a transaction through a creation handle held the context lock
                // while a nested write waited for the tester lock: AB-BA against any
                // tester-locked reader.
                let writeLockHolder = ModelAccess.active?.writeLockOwner ?? _$modelContext._access._reference?.access?.writeLockOwner ?? ModelAccess.current?.writeLockOwner ?? context.fallbackTestAccess?.writeLockOwner
                return context.transaction(writeLockHolder: writeLockHolder, callback)
            }
        } else {
            return callback()
        }
    }


    /// Forces observation notifications for `path` without modifying the stored value.
    ///
    /// Normally, writing an `Equatable` property with the same value it already holds is a no-op —
    /// no observers are notified. This is an intentional optimisation that avoids redundant work.
    ///
    /// `touch` bypasses that optimisation. It fires all registered observation callbacks for the
    /// given property as if the value had changed, even though it hasn't. Use it when external
    /// state that a property *depends on* has changed invisibly — for example:
    ///
    /// - A reference-typed backing store was mutated in-place
    /// - A computed property's result depends on external state invisible to `==`
    ///
    /// ```swift
    /// // External backing object mutated directly — equality check would suppress notification
    /// externalDocument.unsafeReplace(newContent)
    /// node.touch(\.document)   // Force dependents of `document` to re-read
    /// ```
    ///
    /// - Parameter path: The key path of the property whose observers should be notified.
    func touch<V>(_ path: WritableKeyPath<M, V> & Sendable) {
        guard let context = _context else { return }
        context.touch(path, modelContext: _$modelContext)
    }

    private var isDestructed: Bool {
        let src = _$modelContext._source
        return !src._isLive && src.reference.isDestructed && src.reference.context == nil
    }

    /// A removed model reads the dependencies its tree used, without a report: the
    /// values it resolved against when it was removed, or — once those are released with
    /// the last-seen state, and for dependency models, which only exist anchored in the
    /// tree — its last parent's. The default value only when no parent is left either.
    private func removedModelDependency<Value>(lookup: (AnyContext) -> Value, fallback: () -> Value) -> Value {
        let reference = _$modelContext._source.reference
        if let dependencies = reference.lastDependencies {
            let value = DependencyValues.$_current.withValue(dependencies, operation: fallback)
            if !(value is any Model) { return value }
        }
        guard let parent = reference.lastLiveParent else { return fallback() }
        let value = lookup(parent)
        if let dependencyModel = value as? any Model {
            return dependencyModel.withAccessIfPropagateToChildren(access) as! Value
        }
        return value
    }

    subscript<Value>(dynamicMember keyPath: KeyPath<DependencyValues, Value>&Sendable) -> Value {
        // Context first, then "removed?": the other order races a removal on another
        // thread (not removed yet, then no context once the removal released it).
        guard let context = _context else {
            if isDestructed {
                return removedModelDependency(lookup: { $0.dependency(for: keyPath) }, fallback: { Dependency(keyPath).wrappedValue })
            }
            reportModelUseIssue("Accessing dependency `\(String(describing: keyPath).replacingOccurrences(of: "\\DependencyValues.", with: ""))` on an unanchored \(modelTypeName(M.self)) node is not allowed and will be redirected to the default dependency value\(unanchoredHint(wasEverAnchored: _$modelContext._source.reference.wasEverAnchored))", .read)
            return Dependency(keyPath).wrappedValue
        }

        let value = context.dependency(for: keyPath)
        if let dependencyModel = value as? any Model {
            return dependencyModel.withAccessIfPropagateToChildren(access) as! Value
        } else {
            return value
        }
    }

    subscript<Value: DependencyKey>(type: Value.Type) -> Value where Value.Value == Value {
        // Context first, then "removed?": the other order races a removal on another
        // thread (not removed yet, then no context once the removal released it).
        guard let context = _context else {
            if isDestructed {
                return removedModelDependency(lookup: { $0.dependency(for: type) }, fallback: { Dependency(type).wrappedValue })
            }
            reportModelUseIssue("Accessing dependency `\(String(describing: type))` on an unanchored \(modelTypeName(M.self)) node is not allowed and will be redirected to the default dependency value\(unanchoredHint(wasEverAnchored: _$modelContext._source.reference.wasEverAnchored))", .read)
            return Dependency(type).wrappedValue
        }

        let value = context.dependency(for: type)
        if let dependencyModel = value as? any Model {
            return dependencyModel.withAccessIfPropagateToChildren(access) as! Value
        } else {
            return value
        }
    }

    /// Returns `true` if this model has at most one parent in the hierarchy (i.e. it is not shared).
    ///
    /// This property participates in SwiftModel's observation system, so it can be used anywhere
    /// a regular model property can — including `Observed`, `onChange(of:)`, `memoize`, and SwiftUI views:
    ///
    /// ```swift
    /// func onActivate() {
    ///     node.onChange(of: node.isUniquelyReferenced) { _, isExclusive in
    ///         isEditable = isExclusive
    ///     }
    /// }
    /// ```
    var isUniquelyReferenced: Bool {
        _context.map { $0.observedParents.count <= 1 } ?? true
    }


    /// Traverses the model hierarchy and accumulates a result by applying a transform to each visited model.
    ///
    /// This is the primary API for accessing structured information across the model hierarchy.
    /// SwiftModel maintains full knowledge of parent-child relationships, and `reduceHierarchy`
    /// exposes this for custom queries such as collecting values, finding ancestors of a type,
    /// or aggregating data across a subtree.
    ///
    /// The traversal visits each model at most once, even if a model appears in multiple positions
    /// (e.g. shared models, or models reachable via multiple ancestor paths).
    ///
    /// ## Basic Usage
    ///
    /// Collect counts from all descendants:
    ///
    /// ```swift
    /// let total = node.reduceHierarchy(for: .descendants, transform: { ($0 as? CounterModel)?.count }, into: 0) { $0 += $1 }
    /// ```
    ///
    /// Find the nearest ancestor of a specific type:
    ///
    /// ```swift
    /// let appModel = node.mapHierarchy(for: .ancestors) { $0 as? AppModel }.first
    /// ```
    ///
    /// ## Relation Options
    ///
    /// The `relation` parameter is an `OptionSet` controlling which models are visited:
    ///
    /// - `.self` — visits only the model itself
    /// - `.parent` — visits the model's direct parents
    /// - `.ancestors` — visits all ancestors recursively (parents, grandparents, etc.)
    /// - `.children` — visits only direct children
    /// - `.descendants` — visits all descendants recursively
    /// - `.dependencies` — additionally includes dependency models at each visited node
    ///
    /// Options can be combined: `[.self, .ancestors]` visits the model and all of its ancestors.
    ///
    /// ## Observation
    ///
    /// When called from inside an `Observed` closure or a `withObservationTracking` block,
    /// all property accesses made inside `transform` are tracked — including properties on
    /// **ancestor models** (parents, grandparents). The stream re-evaluates whenever any tracked
    /// property on any visited model changes.
    ///
    /// **Structural changes** (adding/removing children) also trigger re-evaluation because
    /// the containing property (e.g. an array) is itself tracked. Newly added models have
    /// their properties tracked starting from the next re-evaluation.
    ///
    /// - Parameters:
    ///   - relation: Which models relative to this node to visit.
    ///   - transform: A closure applied to each visited model. Return `nil` to skip a model.
    ///   - initialResult: The starting accumulator value.
    ///   - updateAccumulatingResult: A closure that folds an element into the accumulator.
    /// - Returns: The final accumulated result.
    func reduceHierarchy<Result, Element>(for relation: ModelRelation, transform: (any Model) throws -> Element?, into initialResult: Result, _ updateAccumulatingResult: (inout Result, Element) throws -> ()) rethrows -> Result {
        if let context = _context {
            return try context.reduceHierarchy(for: relation, transform: {
                try $0.mapModel(access: access, transform)
            }, into: initialResult, updateAccumulatingResult)
        }
        // Removed, and its context already gone: still answer from where it was in the
        // tree — itself (when this node knows its model) and the parent it was removed
        // from, while that is alive. A model that was never anchored has none.
        guard let lastParent = _$modelContext._source.reference.lastLiveParent else { return initialResult }
        var result = initialResult
        if relation.contains(.self), let model = _model, let element = try transform(model) {
            try updateAccumulatingResult(&result, element)
        }
        return try AnyContext.reduceHierarchy(fromLastParent: lastParent, for: relation, transform: {
            try $0.mapModel(access: access, transform)
        }, into: result, updateAccumulatingResult)
    }

    /// Traverses the model hierarchy and returns all non-nil transform results as an array.
    ///
    /// This is a convenience wrapper around `reduceHierarchy` that collects results into an array.
    ///
    /// ```swift
    /// // Find all active tasks across the whole hierarchy
    /// let activeModels = node.mapHierarchy(for: [.self, .descendants]) { $0 as? TaskModel }
    ///
    /// // Collect all ancestor types for debugging
    /// let ancestorNames = node.mapHierarchy(for: .ancestors) { String(describing: type(of: $0)) }
    /// ```
    ///
    /// The order of results follows the traversal order:
    /// - For `.ancestors` / `.parent`: from direct parent towards the root
    /// - For `.children` / `.descendants`: depth-first, children before their children
    ///
    /// - Parameters:
    ///   - relation: Which models relative to this node to visit.
    ///   - transform: A closure applied to each visited model. Return `nil` to exclude a model.
    /// - Returns: An array of all non-nil transformed values, in traversal order.
    func mapHierarchy<Element>(for relation: ModelRelation, transform: (any Model) throws -> Element?) rethrows -> [Element] {
        try reduceHierarchy(for: relation, transform: transform, into: []) {
            $0.append($1)
        }
    }
}

extension ModelNode {
    var modelContext: _ModelContext<M> { _$modelContext }

    func enforcedContext(_ function: StaticString = #function) -> Context<M>? {
        enforcedContext("Calling \(function) on an unanchored \(modelTypeName(M.self)) node is not allowed and has no effect\(unanchoredHint(wasEverAnchored: _$modelContext._source.reference.wasEverAnchored))")
    }

    /// The context for an operation that is a no-op on a removed model (`ifAlive`). Only a
    /// model that was never anchored reports. (`memoize` uses `_context` directly: without a
    /// context it is a plain computed property and reports nothing.)
    func readContext(_ function: StaticString = #function) -> Context<M>? {
        guard let context = _context else {
            if !_$modelContext._source.reference.wasEverAnchored {
                reportModelUseIssue("Calling \(function) on an unanchored \(modelTypeName(M.self)) node is not allowed and has no effect", .call)
            }
            return nil
        }
        return context
    }

    func enforcedContext(_ message: @autoclosure () -> String) -> Context<M>? {
        guard let context = _context else {
            reportModelUseIssue(message(), .call)
            return nil
        }

        return context
    }

    var _context: Context<M>? {
        modelContext.context
    }

    var access: ModelAccess? {
        modelContext.access
    }

    var typeDescription: String { String(describing: M.self) }

    var modelID: ModelID {
        modelContext.modelID
    }
}
