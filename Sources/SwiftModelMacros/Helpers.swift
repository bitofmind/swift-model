import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

extension DeclSyntaxProtocol {
    var isStoredProperty: Bool {
        if let property = self.as(VariableDeclSyntax.self),
           let binding = property.bindings.first,
           let identifier = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier,
           identifier.text != "context" {

            if let accessors = binding.accessorBlock?.accessors.as(AccessorDeclListSyntax.self) {
                for accessor in accessors {
                    let text = accessor.accessorSpecifier.text
                    if text != "willSet" && text != "didSet" {
                        return false
                    }
                }
                return true
            }

            return binding.accessorBlock == nil
        }

        return false
    }
}

extension VariableDeclSyntax {
    var isComputed: Bool {
        if accessorsMatching({ $0 == .keyword(.get) }).count > 0 {
            return true
        } else {
            return bindings.contains { binding in
                if case .getter = binding.accessorBlock?.accessors {
                    return true
                } else {
                    return false
                }
            }
        }
    }

    func accessorsMatching(_ predicate: (TokenKind) -> Bool) -> [AccessorDeclSyntax] {
        let patternBindings = bindings.compactMap { binding in
            binding
        }
        let accessors: [AccessorDeclListSyntax.Element] = patternBindings.compactMap { patternBinding in
            switch patternBinding.accessorBlock?.accessors {
            case .accessors(let accessors):
                return accessors
            default:
                return nil
            }
        }.flatMap { $0 }
        return accessors.compactMap { accessor in
            if predicate(accessor.accessorSpecifier.tokenKind) {
                return accessor
            } else {
                return nil
            }
        }
    }

    /// True when the property carries `@ModelRef`: it references a model owned elsewhere.
    var isModelRef: Bool { hasMacroApplication("ModelRef") }

    /// True when the declaration is `public` (or `open`).
    var isPublic: Bool {
        modifiers.contains { $0.name.tokenKind == .keyword(.public) || $0.name.tokenKind == .keyword(.open) }
    }

    var isInstance: Bool {
        for modifier in modifiers {
            for token in modifier.tokens(viewMode: .all) {
                if token.tokenKind == .keyword(.static) || token.tokenKind == .keyword(.class) {
                    return false
                }
            }
        }
        return true
    }


    /// True when the declared type spells an `any` existential (`any P`, `(any P)?`,
    /// `Optional<any P & Q>`). Such a property may hold a `Model` whose concrete type is only
    /// known at runtime, so `visit(with:)` dispatches it dynamically (`visitExistential`).
    var hasExistentialType: Bool {
        guard let type = bindings.first?.typeAnnotation?.type else { return false }
        return type.tokens(viewMode: .sourceAccurate).contains { $0.tokenKind == .keyword(.any) }
    }

    var isImmutable: Bool {
        return bindingSpecifier.tokenKind == .keyword(.let)
    }

    var isValidForObservation: Bool {
        !isComputed && isInstance && !isImmutable && identifier != nil
    }

    var isValid: Bool {
        !hasMacroApplication("_ModelIgnored") && !hasMacroApplication("ModelDependency")
            && unsupportedPropertyWrapper == nil
    }

    /// A property wrapper `@Model` can't track (`@Dependency`, SwiftUI's and Combine's
    /// wrappers), or nil. `@Model` reports it and leaves the property untracked, rather than
    /// generating accessors the compiler then rejects with errors from inside the expansion.
    var unsupportedPropertyWrapper: AttributeSyntax? {
        for attribute in attributes {
            guard case .attribute(let attr) = attribute,
                  let name = attr.attributeName.as(IdentifierTypeSyntax.self)?.name.text,
                  unsupportedPropertyWrapperNames.contains(name) else { continue }
            return attr
        }
        return nil
    }

    /// True when the getter is `private` or `fileprivate` (not merely the setter).
    ///
    /// `private(set) var x` has an accessible getter — only the setter is restricted,
    /// so this returns `false`. A plain `private var x` or `fileprivate var x` restricts
    /// the getter and returns `true`.
    var isPrivateGetter: Bool {
        for modifier in modifiers {
            switch modifier.name.tokenKind {
            case .keyword(.private), .keyword(.fileprivate):
                // `private(set)` has a detail clause ("set") — only the setter is restricted.
                // `private` with no detail restricts both getter and setter.
                if modifier.detail == nil {
                    return true
                }
            default:
                break
            }
        }
        return false
    }

    func hasMacroApplication(_ name: String) -> Bool {
        for attribute in attributes {
            switch attribute {
            case .attribute(let attr):
                if attr.attributeName.tokens(viewMode: .all).map({ $0.tokenKind }) == [.identifier(name)] {
                    return true
                }
            default:
                break
            }
        }
        return false
    }

    /// The first attribute that applies the macro `name`, if any.
    func macroApplicationAttribute(_ name: String) -> AttributeSyntax? {
        for attribute in attributes {
            if case .attribute(let attr) = attribute,
               attr.attributeName.tokens(viewMode: .all).map({ $0.tokenKind }) == [.identifier(name)] {
                return attr
            }
        }
        return nil
    }

    func privatePrefixed(_ prefix: String, addingAttribute attribute: AttributeSyntax) -> VariableDeclSyntax {
        VariableDeclSyntax(
            leadingTrivia: leadingTrivia,
            attributes: attributes + [.attribute(attribute)],
            modifiers: modifiers.privatePrefixed(prefix),
            bindingSpecifier: TokenSyntax(bindingSpecifier.tokenKind, leadingTrivia: .space, trailingTrivia: .space, presence: .present),
            bindings: bindings.privatePrefixed(prefix),
            trailingTrivia: trailingTrivia
        )
    }

}

extension PatternBindingListSyntax {
    func privatePrefixed(_ prefix: String) -> PatternBindingListSyntax {
        var bindings = self.map { $0 }
        for index in 0..<bindings.count {
            let binding = bindings[index]
            if let identifier = binding.pattern.as(IdentifierPatternSyntax.self) {
                bindings[index] = PatternBindingSyntax(
                    leadingTrivia: binding.leadingTrivia,
                    pattern: IdentifierPatternSyntax(
                        leadingTrivia: identifier.leadingTrivia,
                        identifier: identifier.identifier.privatePrefixed(prefix),
                        trailingTrivia: identifier.trailingTrivia
                    ),
                    typeAnnotation: binding.typeAnnotation,
                    initializer: binding.initializer,
                    accessorBlock: nil,// binding.accessorBlock,
                    trailingComma: binding.trailingComma,
                    trailingTrivia: binding.trailingTrivia)

            }
        }

        return PatternBindingListSyntax(bindings)
    }
}

extension TokenSyntax {
    func privatePrefixed(_ prefix: String) -> TokenSyntax {
        switch tokenKind {
        case .identifier(let identifier):
            return TokenSyntax(.identifier(prefix + identifier), leadingTrivia: leadingTrivia, trailingTrivia: trailingTrivia, presence: presence)
        default:
            return self
        }
    }
}

extension DeclModifierListSyntax {
    func privatePrefixed(_ prefix: String) -> DeclModifierListSyntax {
        let modifier: DeclModifierSyntax = DeclModifierSyntax(name: "private", trailingTrivia: .space)
        return [modifier] + filter {
            switch $0.name.tokenKind {
            case .keyword(let keyword):
                switch keyword {
                case .fileprivate: fallthrough
                case .private: fallthrough
                case .internal: fallthrough
                case .public:
                    return false
                default:
                    return true
                }
            default:
                return true
            }
        }
    }
}

extension VariableDeclSyntax {
    var identifierPattern: IdentifierPatternSyntax? {
        bindings.first?.pattern.as(IdentifierPatternSyntax.self)
    }

    var identifier: TokenSyntax? {
        identifierPattern?.identifier.trimmed
    }
}

extension DeclGroupSyntax {
    var definedVariables: [VariableDeclSyntax] {
        memberBlock.members.compactMap { member in
            member.decl.as(VariableDeclSyntax.self)
        }
    }
}

/// Returns true if the type syntax denotes a function type, looking through
/// attributes (`@Sendable`/`@escaping`), `Optional` wrappers, and a single-element
/// parenthesised tuple (`((X) -> Y)`).
///
/// Used to give function-typed `@Model` properties a plain `get` accessor instead
/// of the usual `_read` coroutine — see `makeGetSet` in `ModelTrackedMacro` for why.
func isFunctionType(_ type: TypeSyntax?) -> Bool {
    guard let type else { return false }
    if type.is(FunctionTypeSyntax.self) { return true }
    if let attributed = type.as(AttributedTypeSyntax.self) {
        return isFunctionType(attributed.baseType)
    }
    if let optional = type.as(OptionalTypeSyntax.self) {
        return isFunctionType(optional.wrappedType)
    }
    if let iuo = type.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) {
        return isFunctionType(iuo.wrappedType)
    }
    // A parenthesised function type parses as a one-element tuple, e.g. `((X) -> Y)`.
    if let tuple = type.as(TupleTypeSyntax.self), tuple.elements.count == 1,
       let only = tuple.elements.first {
        return isFunctionType(only.type)
    }
    return false
}

extension VariableDeclSyntax {
    /// True when the (explicitly annotated) stored-property type is a function type.
    /// Inferred closure properties (`var cb = { ... }`) have no annotation and report `false`.
    var hasFunctionType: Bool {
        isFunctionType(bindings.first?.typeAnnotation?.type)
    }
}

extension TypeSyntaxProtocol {
    /// The trailing identifier of a type as written, or `nil` for types that have none
    /// (function types, tuples, …).
    ///
    /// `Model` → `"Model"`, `SwiftModel.Model` → `"Model"`, `@unchecked Sendable` →
    /// `"Sendable"`. Used to compare an inheritance-clause entry against a bare protocol
    /// name without resorting to substring matching on `trimmedDescription` — that would
    /// both over-match (`ModelContainer` contains `Model`) and, since swift-syntax 603,
    /// resolve to the macOS 13+ `StringProtocol.contains(_:)` overload, which this
    /// macOS 11-deployment package can't use.
    var trailingIdentifier: String? {
        if let identifier = self.as(IdentifierTypeSyntax.self) {
            return identifier.name.text
        }
        if let member = self.as(MemberTypeSyntax.self) {
            return member.name.text
        }
        if let attributed = self.as(AttributedTypeSyntax.self) {
            return attributed.baseType.trailingIdentifier
        }
        return nil
    }
}

/// Property wrappers that can't be used on a `@Model` property (see `unsupportedPropertyWrapper`).
/// Matched by name: a macro sees syntax only, so a user's own wrapper isn't recognised.
let unsupportedPropertyWrapperNames: Set<String> = [
    "Dependency",
    "State", "Binding", "Bindable", "Environment", "EnvironmentObject", "ObservedObject",
    "StateObject", "AppStorage", "SceneStorage", "FocusState", "GestureState", "Namespace",
    "Query", "Published",
]
