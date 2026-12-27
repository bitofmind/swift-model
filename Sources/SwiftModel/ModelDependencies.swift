import Dependencies
import Foundation

/// A mutable container of dependency overrides passed to `withDependencies` or `withAnchor`.
///
/// `ModelDependencies` wraps `swift-dependencies`' `DependencyValues` and adds tracking of
/// any model-typed dependencies so they can be managed as part of the model hierarchy.
///
/// You interact with `ModelDependencies` through its `@dynamicMemberLookup` subscript, which
/// mirrors the `DependencyValues` key path syntax:
///
/// ```swift
/// let model = AppModel().withAnchor {
///     $0.uuid = .incrementing
///     $0.continuousClock = ImmediateClock()
///     $0.apiClient = .mock
/// }
/// ```
@dynamicMemberLookup
public struct ModelDependencies: Sendable {
    var dependencies: DependencyValues
    /// The dependency models these layers set.
    var models: [AnyHashableSendable: any Model] = [:]
    /// The keys these layers set, with a name for reports, in the same key form
    /// `AnyContext.dependency(for:)` reads them by.
    var overriddenKeys: [AnyHashableSendable: String] = [:]
    /// The lock of the tree being configured, which tells its live models from others'.
    private let treeLock: NSRecursiveLock
    private let copies = LockedValue<[AnyHashableSendable: ReadCopy]>([:])

    init(dependencies: DependencyValues, treeLock: NSRecursiveLock) {
        self.dependencies = dependencies
        self.treeLock = treeLock
    }

    /// The copy handed out for a dependency model that was read here, but not set.
    ///
    /// A model is backed by a reference, so `$0.store.value = 5` only reads `$0.store` and then
    /// writes into the model it got. That one isn't this tree's to change: it is the
    /// `static let` default every tree starts from, live in another tree, or set by an ancestor
    /// for its own subtree. So the write goes to a copy, and `adoptCopies` makes it an override.
    private struct ReadCopy: @unchecked Sendable {
        var model: any Model
        var version: Int
        var name: String
        var store: (inout DependencyValues) -> Void
    }

    private func reading<Value>(_ value: Value, key: AnyHashableSendable, name: @autoclosure () -> String, store: @escaping (inout DependencyValues, Value) -> Void) -> Value {
        guard models[key] == nil, let model = value as? any Model else { return value }
        func copy<M: Model>(_ model: M) -> M? {
            if let context = model.context, context.lock === treeLock { return nil }
            return model.unclaimedCopy(keepsRemovedIdentity: false)
        }
        if let existing = copies.withValueInPlace({ $0[key]?.model }) { return existing as? Value ?? value }
        guard let copy = copy(model), let typed = copy as? Value else { return value }
        let entry = ReadCopy(model: copy, version: copy.setupVersion, name: name()) { store(&$0, typed) }
        copies.withValueInPlace { $0[key] = entry }
        return typed
    }

    /// Makes the copies handed out by the layer that just ran overrides, as if it had set them:
    /// those it changed or stored in another dependency, and for the root every one, so that a
    /// model the closure keeps for later is the live one. Any other read has no effect.
    mutating func adoptCopies(isRoot: Bool) {
        let read = copies.withValueInPlace { copies in
            defer { copies = [:] }
            return copies
        }
        guard !read.isEmpty else { return }
        let set = Set(models.values.map(\.referenceIdentity))
        for (key, copy) in read where models[key] == nil {
            guard isRoot || copy.model.setupVersion != copy.version || set.contains(copy.model.referenceIdentity) else { continue }
            copy.store(&dependencies)
            models[key] = copy.model
            overriddenKeys[key] = copy.name
        }
    }

    private mutating func didSet<Value>(_ value: Value, key: AnyHashableSendable, name: String) {
        overriddenKeys[key] = name
        if let model = value as? any Model {
            models[key] = model
        }
    }

    public subscript<Key: DependencyKey>(type: Key.Type) -> Key.Value {
        get {
            reading(dependencies[type], key: AnyHashableSendable(ObjectIdentifier(type)), name: String(describing: type)) { $0[Key.self] = $1 }
        }
        set {
            dependencies[type] = newValue
            didSet(newValue, key: AnyHashableSendable(ObjectIdentifier(type)), name: String(describing: type))
        }
    }

    public subscript<Value>(dynamicMember key: WritableKeyPath<DependencyValues, Value> & Sendable) -> Value {
        get {
            reading(dependencies[keyPath: key], key: AnyHashableSendable(key), name: String(describing: key)) { $0[keyPath: key] = $1 }
        }
        set {
            dependencies[keyPath: key] = newValue
            didSet(newValue, key: AnyHashableSendable(key), name: String(describing: key))
        }
    }
}

extension Model {
    fileprivate var referenceIdentity: ObjectIdentifier { ObjectIdentifier(modelContext._source.reference) }

    /// Changes with each write to this model, or to one it holds, before it is anchored.
    fileprivate var setupVersion: Int {
        reduceValue(with: SetupVersionReducer.self, initialValue: 0)
    }
}

private struct SetupVersionReducer: ValueReducer {
    static func reduce<M: Model>(value: inout Int, model: M) {
        value += model.modelContext._source.reference._stateVersion
    }
}
