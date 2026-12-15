import Foundation
import CustomDump
import IssueReporting

extension String {
    func indent(by indent: Int) -> String {
        let indentation = String(repeating: " ", count: indent)
        return indentation + replacingOccurrences(of: "\n", with: "\n\(indentation)")
    }

    /// Strips the getter/setter suffix that `#function` appends in some Swift versions.
    /// In a computed property `var isDarkMode: ... { ... }`, `#function` captures the
    /// bare name `"isDarkMode"`, so usually no stripping is needed. This guard handles
    /// any edge-case where the compiler emits `"isDarkMode.getter"`.
    var sanitizedPropertyName: String {
        if let dot = firstIndex(of: ".") {
            return String(self[..<dot])
        }
        return self
    }
}

func diffMessage<T>(expected: T, actual: T, title: @autoclosure () -> String) -> String? {
    let equality = isEqual(expected, actual)
    if equality == true {
        return nil
    }
    let message = diff(expected, actual, format: .proportional)
        .map { "\($0.indent(by: 4))\n\n(Expected: −, Actual: +)" }
    
    if let message {
        return "\(title()): …\n\n" + message
    }
    
    if equality == false {
        return """
        \(title()): …
            Expected:
            \(String(customDumping: expected).indent(by: 2))
            Actual:
            \(String(customDumping: actual).indent(by: 2))
        """
    }
    
    return nil
}


func isEqual<T>(_ lhs: T, _ rhs: T) -> Bool? {
    guard let lhs = lhs as? any Equatable else {
        return nil
    }

    return lhs.isEqual(rhs as! any Equatable)
}

func isEqual<L, R>(_ lhs: L, _ rhs: R) -> Bool? {
    guard let lhs = lhs as? R, let lhs = lhs as? any Equatable, let rhs = rhs as? any Equatable else {
        return nil
    }

    return lhs.isEqual(rhs)
}

extension Equatable {
    func isEqual(_ other: any Equatable) -> Bool {
        guard let other = other as? Self else {
            return other.isExactlyEqual(self)
        }
        return self == other
    }

    private func isExactlyEqual(_ other: any Equatable) -> Bool {
        guard let other = other as? Self else {
            return false
        }
        return self == other
    }
}

// MARK: - Property name cache

/// Cache key: (model type, keypath). Both are structural — independent of instance values.
private struct PropertyNameCacheKey: Hashable, @unchecked Sendable {
    let typeID: ObjectIdentifier
    let path: AnyKeyPath
}

private let _propertyNameCacheLock = NSLock()
nonisolated(unsafe) private var _propertyNameCache: [PropertyNameCacheKey: String] = [:]

func propertyName<M: Model, State>(from model: M, path: WritableKeyPath<M, State>) -> String? {
    let key = PropertyNameCacheKey(typeID: ObjectIdentifier(M.self), path: path)

    // Fast path: return cached name without re-running Mirror or visitIndex.
    _propertyNameCacheLock.lock()
    let cached = _propertyNameCache[key]
    _propertyNameCacheLock.unlock()
    if let cached { return cached }

    // Slow path (first call per (M, path)): enumerate Mirror children and find the index
    // via visitIndex. includeChildrenInMirror makes @Model expose its stored properties
    // to Mirror, which is suppressed by default. Without it, children is always empty.
    let names = visitedPropertyNames(of: model)
    guard let index = model.visitIndex(of: path), names.count > index,
          let name = names[index] else { return nil }
    _propertyNameCacheLock.withLock { _propertyNameCache[key] = name }
    return name
}

/// The names of `model`'s visited properties, indexed like `visit(with:)` visits them. The
/// custom mirror's children line up with the visit order unless the model has `@_ModelIgnored`
/// stored properties (listed by the mirror, not visited); then the macro supplies the names.
private func visitedPropertyNames<M: Model>(of model: M) -> [String?] {
    if let names = M._visitedPropertyNames { return names }
    return threadLocals.withValue(true, at: \.includeChildrenInMirror) {
        Mirror(reflecting: model.withAccess(nil)).children.map(\.label)
    }
}

/// `propertyName(from:path:)` for a type-erased path. Uncached: only used by
/// diagnostics that run once per finding.
func propertyName<M: Model>(from model: M, anyPath path: AnyKeyPath) -> String? {
    let names = visitedPropertyNames(of: model)
    var visitor = AnyIndexVisitor<M>(path: path)
    model.visit(with: &visitor, includeSelf: false)
    guard let index = visitor.foundIndex, names.count > index else { return nil }
    return names[index]
}

/// `IndexVisitor` matching a type-erased path.
struct AnyIndexVisitor<State>: _ModelVisitor {
    let path: AnyKeyPath
    var foundIndex: Int?
    var index = 0

    private mutating func check<T>(_ path: KeyPath<State, T>) {
        if foundIndex == nil, path == self.path {
            foundIndex = index
        }
        index += 1
    }

    mutating func visit<T>(path: KeyPath<State, T>) { check(path) }
    mutating func visit<T>(path: WritableKeyPath<State, T>) { check(path) }
    mutating func visit<T: Model>(path: WritableKeyPath<State, T>) { check(path) }
    mutating func visit<T: ModelContainer>(path: WritableKeyPath<State, T>) { check(path) }
    mutating func visitCollection<C: MutableCollection>(path: WritableKeyPath<State, C>) where C: Sendable, C.Element: Model & Identifiable & Sendable, C.Index: Sendable, C.Element.ID: Sendable { check(path) }
    mutating func visitContainerCollection<C: MutableCollection>(path: WritableKeyPath<State, C>) where C.Element: ModelContainer & Identifiable & Sendable, C: Sendable, C.Index: Sendable, C.Element.ID: Sendable { check(path) }
}

extension ModelContainer {
    func visitIndex<T>(of path: WritableKeyPath<Self, T>) -> Int? {
        var visitor = IndexVisitor(path: path)
        visit(with: &visitor, includeSelf: false)
        return visitor.foundIndex
    }
}

struct IndexVisitor<State, Child>: _ModelVisitor {
    let path: WritableKeyPath<State, Child>
    var foundIndex: Int?
    var index = 0

    private mutating func check<T>(_ path: KeyPath<State, T>) {
        if path == self.path {
            foundIndex = index
        }

        index += 1
    }

    mutating func visit<T>(path: KeyPath<State, T>) { check(path) }
    mutating func visit<T>(path: WritableKeyPath<State, T>) { check(path) }
    mutating func visit<T: Model>(path: WritableKeyPath<State, T>) { check(path) }
    mutating func visit<T: ModelContainer>(path: WritableKeyPath<State, T>) { check(path) }
    // Collections of models arrive through these instead of `visit(path:)`. The
    // protocol defaults are no-ops, so without them a collection went uncounted and
    // every later property was named after the one before it.
    mutating func visitCollection<C: MutableCollection>(path: WritableKeyPath<State, C>) where C: Sendable, C.Element: Model & Identifiable & Sendable, C.Index: Sendable, C.Element.ID: Sendable { check(path) }
    mutating func visitContainerCollection<C: MutableCollection>(path: WritableKeyPath<State, C>) where C.Element: ModelContainer & Identifiable & Sendable, C: Sendable, C.Index: Sendable, C.Element.ID: Sendable { check(path) }
}

func isSame<each T: Equatable>(_ lhs: (repeat each T), _ rhs: (repeat each T)) -> Bool {
    for (left, right) in repeat (each lhs, each rhs) {
        guard left == right else {
            return false
        }
    }
    return true
}

func isSame<each T: Equatable>(_ lhs: (repeat each T)?, _ rhs: (repeat each T)?) -> Bool {
    switch (lhs, rhs) {
    case let (lhs?, rhs?):
        for (left, right) in repeat (each lhs, each rhs) {
            guard left == right else {
                return false
            }
        }
        return true
    case (nil, nil):
        return true
    default:
        return false
    }
}
