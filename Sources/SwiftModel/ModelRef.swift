import Foundation
import CustomDump

/// A reference to a model that is owned somewhere else.
///
/// Storing a model in a `@Model` property makes that property its owner: the model is placed
/// under it in the hierarchy and lives as long as it is held there. A `ModelRef` only points:
/// it never anchors the model, never keeps it alive and never changes its place in the
/// hierarchy. Use it for state that refers to models living elsewhere, such as the hovered,
/// selected or inspected item.
///
/// In a `@Model` (and in plain structs), write it as an attribute:
///
/// ```swift
/// @Model struct HoverState {
///     @ModelRef var hovered: (any EditableItem)?
///     @ModelRef var selection: [SegmentModel] = []
/// }
///
/// hover.hovered = segment          // a reference; `segment` keeps its owner
/// hover.hovered?.title             // reads the segment itself
/// hover.$hovered.alive              // nil once the segment is removed
/// ```
///
/// Where an attribute cannot go (an enum payload, a dictionary value, a tuple), use the type:
///
/// ```swift
/// @ModelContainer enum Focus {
///     case segment(ModelRef<SegmentModel>)
///     case media(MediaModel)              // an owned child, as usual
/// }
/// ```
///
/// `Value` may be a model, an optional or `any` existential of one, or a collection of them.
/// Two references are equal when they point at the same model instances, whatever their
/// state.
///
/// A model's liveness can change on another thread right after it is checked, so ``alive`` and
/// ``isAlive`` are for display and observation. To act on the model only while it is alive,
/// use ``ifAlive(_:)``.
public struct ModelRef<Value: Sendable>: Sendable {
    /// The referenced value, alive or not. A removed model keeps its last state for a while
    /// after its removal, then reads its initial values.
    public var wrappedValue: Value

    public init(wrappedValue: Value) {
        self.wrappedValue = wrappedValue
    }

    public init(_ value: Value) {
        self.wrappedValue = value
    }

    /// The reference itself, so `$property` reaches ``alive`` and ``ifAlive(_:)``.
    public var projectedValue: ModelRef<Value> { self }
}

// MARK: - Liveness

public extension ModelRef {
    /// True when the reference points at at least one model and every model it points at is
    /// alive: anchored and not removed.
    ///
    /// Reading it in an observed context (a view, `Observed`, `memoize`) registers on the
    /// referenced models, so the observer updates when one is removed.
    var isAlive: Bool {
        let models = _referencedModels(in: wrappedValue)
        return !models.isEmpty && models.allSatisfy { _isAliveObserved($0) }
    }

    /// The value while every model it points at is alive, otherwise `nil`.
    @_disfavoredOverload
    var alive: Value? {
        isAlive ? wrappedValue : nil
    }

    /// Runs `body` with the value unless a model it points at was already removed, and tells
    /// whether it ran to the end with every model still alive.
    ///
    /// Writes in `body` that land on a model removed meanwhile (on another thread) are dropped
    /// without a report, as in ``ModelNode/ifAlive(_:)``.
    @discardableResult @_disfavoredOverload
    func ifAlive<R, E: Error>(_ body: (Value) throws(E) -> R) throws(E) -> R? {
        try _ifAlive(models: _referencedModels(in: wrappedValue)) { () throws(E) -> R in try body(wrappedValue) }
    }
}

public extension ModelRef where Value: _ModelRefOptional {
    /// The model while it is alive, otherwise `nil`. Also `nil` when the reference holds `nil`.
    var alive: Value.Wrapped? {
        isAlive ? wrappedValue._modelRefWrapped : nil
    }

    /// Runs `body` with the model unless the reference holds `nil` or the model was removed.
    @discardableResult
    func ifAlive<R, E: Error>(_ body: (Value.Wrapped) throws(E) -> R) throws(E) -> R? {
        guard let wrapped = wrappedValue._modelRefWrapped else { return nil }
        return try _ifAlive(models: _referencedModels(in: wrapped)) { () throws(E) -> R in try body(wrapped) }
    }
}

public extension ModelRef where Value: RangeReplaceableCollection, Value.Element: Sendable {
    /// The elements whose models are still alive, in order.
    var alive: Value {
        Value(wrappedValue.filter { element in
            let models = _referencedModels(in: element)
            return !models.isEmpty && models.allSatisfy { _isAliveObserved($0) }
        })
    }
}

/// Implemented by `Optional` so ``ModelRef`` can flatten `alive` for optional values.
public protocol _ModelRefOptional {
    associatedtype Wrapped
    var _modelRefWrapped: Wrapped? { get }
}

extension Optional: _ModelRefOptional {
    public var _modelRefWrapped: Wrapped? { self }
}

// MARK: - Identity

extension ModelRef: Equatable {
    public static func == (lhs: Self, rhs: Self) -> Bool {
        _referencedModels(in: lhs.wrappedValue).map(\.modelID) == _referencedModels(in: rhs.wrappedValue).map(\.modelID)
    }
}

extension ModelRef: Hashable {
    public func hash(into hasher: inout Hasher) {
        for model in _referencedModels(in: wrappedValue) {
            hasher.combine(model.modelID)
        }
    }
}

extension ModelRef: CustomStringConvertible, CustomDumpStringConvertible {
    public var description: String {
        let models = _referencedModels(in: wrappedValue)
        let list = models.map { "\(modelTypeName(type(of: $0)))(\($0.modelID))" }.joined(separator: ", ")
        return "ModelRef(\(list.isEmpty ? "nil" : list))"
    }

    public var customDumpDescription: String { description }
}

// MARK: - Internals

/// The models a referenced value holds: the value itself when it is a model (an optional or
/// existential one included), or the models among a collection's elements.
func _referencedModels(in value: Any) -> [any Model] {
    if let model = value as? any Model {
        return [model]
    }
    if let sequence = value as? any Sequence {
        return _elements(of: sequence).flatMap { element -> [any Model] in
            let mirror = Mirror(reflecting: element)
            if mirror.displayStyle == .tuple {
                // A dictionary element: look at the value (and the key, harmlessly).
                return mirror.children.flatMap { _referencedModels(in: $0.value) }
            }
            return _referencedModels(in: element)
        }
    }
    return []
}

private func _elements<S: Sequence>(of sequence: S) -> [Any] {
    sequence.map { $0 as Any }
}

/// Live means anchored and not removed. Registers observation of the model's parents
/// relationship, which changes when the model is removed.
func _isAliveObserved(_ model: any Model) -> Bool {
    guard let context = model.anyContext else { return false }
    context.willAccessParents()
    return !context.isDestructed
}

/// `ModelNode.ifAlive` for a set of models: runs `body` only if all are alive, silences writes
/// that land on one removed meanwhile, and returns nil unless all were still alive at the end.
func _ifAlive<R, E: Error>(models: [any Model], _ body: () throws(E) -> R) throws(E) -> R? {
    let contexts = models.compactMap(\.anyContext)
    guard !contexts.isEmpty, contexts.count == models.count, !contexts.contains(where: \.isDestructed) else { return nil }

    // One scope per model, nested, so a write to any of them that was removed meanwhile is
    // expected rather than reported.
    var scopes: [AliveScope] = []
    var parent = AliveScope.current
    for context in contexts {
        let scope = AliveScope(owner: TaskOwner(context), parent: parent)
        scopes.append(scope)
        parent = scope
    }
    defer { scopes.forEach { $0.close() } }

    let result: Result<R, E> = AliveScope.$current.withValue(parent) {
        do throws(E) { return .success(try body()) } catch { return .failure(error) }
    }
    let value = try result.get()
    return contexts.contains(where: \.isDestructed) ? nil : value
}
