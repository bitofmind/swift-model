import Foundation

/// Type-level lookup of the `@ModelExcluded(.modifications)` properties of a model type.
///
/// Which properties a model type excludes is fixed by its declaration, so it is worked out
/// once per type (one traversal of a model instance, the same way `trackUndo` and the test
/// harness classify properties) and cached as tracked-property indices. A context resolves
/// it lazily, the first time a modification notification is built for it, so the tracked
/// read and write paths pay nothing for it.
enum ModelExclusions {
    private static let cache = LockedBox<[ObjectIdentifier: Set<Int>]>([:])

    /// The tracked-property indices of `M` marked `.modifications`. Must be called with
    /// `context.lock` held (it maps key paths to indices through the context's table).
    static func modificationExcludedIndices<M: Model>(of context: Context<M>) -> Set<Int> {
        let key = ObjectIdentifier(M.self)
        if let cached = cache.withLock({ $0[key] }) { return cached }
        var collector = ModificationExclusionCollector<M>()
        context._modelSeed.visit(with: &collector, includeSelf: false)
        let indices = Set(collector.paths.compactMap { context.trackedIndex(of: $0) })
        cache.withLock { $0[key] = indices }
        return indices
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// Collects the `_ModelState`-level paths of the properties marked `.modifications`.
private struct ModificationExclusionCollector<State: Model>: _ModelVisitor {
    var paths: [AnyKeyPath] = []

    var _isModelStateVisitor: Bool { true }

    mutating func _visitModelStatePath<N: Model, T>(_ statePath: WritableKeyPath<N._ModelState, T>, forState: N.Type, visibility: PropertyVisibility) {
        if visibility.exclusions.contains(.modifications) { paths.append(statePath) }
    }

    mutating func _visitModelExistentialStatePath<N: Model, T>(_ statePath: WritableKeyPath<N._ModelState, T>, forState: N.Type, visibility: PropertyVisibility) {
        if visibility.exclusions.contains(.modifications) { paths.append(statePath) }
    }
}
