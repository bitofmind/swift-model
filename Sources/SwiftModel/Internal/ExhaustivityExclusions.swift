import Dependencies
import Foundation

/// What kept a write out of exhaustivity. Written to the audit log as `"excluded"`.
enum ExhaustivityExclusionSource: String, Sendable {
    /// `@ModelExcluded` on the property.
    case attribute
    /// `excluded:` on the storage key.
    case storage
    /// A test-side `excluding:` key path (suite, test or block).
    case test
}

/// One scope's test-side exhaustivity overrides: the key paths of an `excluding:` and an
/// `including:` argument of a `.modelTesting` trait or a `withExhaustivity` block.
///
/// Layers stack from the outermost scope to the innermost; the innermost layer that names a
/// property decides, and a property no layer names falls back to what the model declares
/// (`@ModelExcluded`, storage `excluded:`). Within one layer `including:` beats `excluding:`.
///
/// A `\Model.property` key path names that property on every instance of the model type; a
/// `\EnvironmentKeys.x` / `\LocalKeys.x` / `\PreferenceKeys.x` key path names that storage key
/// on every model. The user-visible `\Model.property` is mapped to its backing storage path
/// once per model type, the first time a write to that type reaches the harness.
package final class ExclusionLayer: @unchecked Sendable {
    enum Target {
        case property(root: ObjectIdentifier, path: AnyKeyPath)
        case storage(AnyHashableSendable)
    }

    /// `_ModelState`-level paths of the targets that name properties of one model type.
    struct Resolved {
        var excluding: Set<AnyKeyPath> = []
        var including: Set<AnyKeyPath> = []
    }

    let excluding: [Target]
    let including: [Target]
    private let lock = NSLock()
    private var resolvedByType: [ObjectIdentifier: Resolved] = [:]

    package var isEmpty: Bool { excluding.isEmpty && including.isEmpty }

    package init(excluding: [AnyKeyPath], including: [AnyKeyPath]) {
        self.excluding = excluding.map(Self.target(for:))
        self.including = including.map(Self.target(for:))
    }

    private static func target(for path: AnyKeyPath) -> Target {
        let root = type(of: path).rootType
        let storageHost: Any?
        if root == EnvironmentKeys.self {
            storageHost = EnvironmentKeys()
        } else if root == LocalKeys.self {
            storageHost = LocalKeys()
        } else if root == PreferenceKeys.self {
            storageHost = PreferenceKeys()
        } else {
            storageHost = nil
        }
        if let storageHost, let descriptor = storageHost[keyPath: path] as? any _StorageKeyDescriptor {
            return .storage(descriptor._exclusionKey)
        }
        return .property(root: ObjectIdentifier(root), path: path)
    }

    /// The decision for a storage key: `true` excluded, `false` included, `nil` this layer is silent.
    func verdict(forStorage key: AnyHashableSendable) -> Bool? {
        if including.contains(where: { if case .storage(let k) = $0 { return k == key } else { return false } }) { return false }
        if excluding.contains(where: { if case .storage(let k) = $0 { return k == key } else { return false } }) { return true }
        return nil
    }

    /// The decision for a property of `M` at its `_ModelState` path: `true` excluded, `false`
    /// included, `nil` this layer is silent. Must not be called with a lock held that a model
    /// read can contend (it reads the live model once per type to map key paths).
    func verdict<M: Model>(forStatePath path: AnyKeyPath, in context: Context<M>) -> Bool? {
        let resolved = resolved(for: context)
        if resolved.including.contains(path) { return false }
        if resolved.excluding.contains(path) { return true }
        return nil
    }

    private func resolved<M: Model>(for context: Context<M>) -> Resolved {
        let key = ObjectIdentifier(M.self)
        if let cached = lock.withLock({ resolvedByType[key] }) { return cached }
        var resolved = Resolved()
        func backingPaths(_ targets: [Target]) -> Set<AnyKeyPath> {
            let wanted: [PartialKeyPath<M>] = targets.compactMap {
                if case .property(let root, let path) = $0, root == ObjectIdentifier(M.self) { return path as? PartialKeyPath<M> }
                return nil
            }
            guard !wanted.isEmpty else { return [] }
            // Same technique as `trackUndo(\.x)`: read each user-visible path on the live model
            // while a collector is the active access; the read reports the backing storage path.
            let collector = BackingPathCollector<M>()
            usingActiveAccess(collector) {
                for path in wanted { _ = context.model[keyPath: path] }
            }
            return Set(collector.paths.map { $0 as AnyKeyPath })
        }
        resolved.excluding = backingPaths(excluding)
        resolved.including = backingPaths(including)
        lock.withLock { resolvedByType[key] = resolved }
        return resolved
    }
}
