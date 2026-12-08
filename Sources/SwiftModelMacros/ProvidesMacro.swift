import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

private enum ProvidesDiagnostic: DiagnosticMessage {
    case notInModel
    case requiresInstanceProperty
    case conflictsWith(String)
    case duplicateKey(String)

    var message: String {
        switch self {
        case .notInModel:
            return "@Provides can only be applied to a property of a @Model struct"
        case .requiresInstanceProperty:
            return "@Provides requires a single instance property"
        case .conflictsWith(let other):
            return "@Provides cannot be combined with @\(other)"
        case .duplicateKey(let key):
            return "\(key) is already provided by another property of this model"
        }
    }

    var diagnosticID: MessageID {
        switch self {
        case .notInModel: return MessageID(domain: "SwiftModelMacros", id: "Provides.notInModel")
        case .requiresInstanceProperty: return MessageID(domain: "SwiftModelMacros", id: "Provides.requiresInstanceProperty")
        case .conflictsWith: return MessageID(domain: "SwiftModelMacros", id: "Provides.conflictsWith")
        case .duplicateKey: return MessageID(domain: "SwiftModelMacros", id: "Provides.duplicateKey")
        }
    }

    var severity: DiagnosticSeverity { .error }
}

/// `@Provides(\.key) var x`: a marker with no expansion of its own. `@Model` reads it and
/// generates `_provideValues(to:)`, which registers `{ $0.x }` as the provider of the key.
/// The key path is copied verbatim, so its type, and that it matches the property's type,
/// are checked by the compiler, not here.
public struct ProvidesMacro: PeerMacro {
    public static func expansion<C: MacroExpansionContext, D: DeclSyntaxProtocol>(
        of node: AttributeSyntax, providingPeersOf declaration: D, in context: C
    ) throws -> [DeclSyntax] {
        func report(_ message: ProvidesDiagnostic) {
            context.diagnose(Diagnostic(node: node, message: message))
        }

        guard isInsideModel(context) else {
            report(.notInModel)
            return []
        }
        guard let property = declaration.as(VariableDeclSyntax.self),
              property.isInstance, property.bindings.count == 1,
              property.identifier != nil else {
            report(.requiresInstanceProperty)
            return []
        }
        // An ignored property is not observed, so its readers would never learn it changed.
        for other in ["_ModelIgnored", "ModelIgnored"] where property.hasMacroApplication(other) {
            report(.conflictsWith(other))
            return []
        }
        return []
    }

    /// True when the property is declared directly in a `@Model` type.
    private static func isInsideModel(_ context: some MacroExpansionContext) -> Bool {
        guard let enclosing = context.lexicalContext.first else { return false }
        let attributes = enclosing.as(StructDeclSyntax.self)?.attributes
            ?? enclosing.as(ExtensionDeclSyntax.self)?.attributes
        return attributes?.contains { element in
            guard case .attribute(let attribute) = element else { return false }
            return attribute.attributeName.trailingIdentifier == "Model"
        } ?? false
    }

    /// The `@Model` side: one `providers.provide(...)` per `@Provides` property, and a
    /// diagnostic on a key provided twice (the nearest-provider rule can't pick between
    /// two properties of the same model).
    static func provideCalls(for declaration: some DeclGroupSyntax, in context: some MacroExpansionContext) -> [String] {
        var seen = Set<String>()
        var calls: [String] = []
        for member in declaration.definedVariables where member.isInstance {
            guard let identifier = member.identifier,
                  let attribute = member.macroApplicationAttribute("Provides"),
                  case .argumentList(let list)? = attribute.arguments,
                  let key = list.first?.expression.trimmedDescription else { continue }
            if !seen.insert(key).inserted {
                context.diagnose(Diagnostic(node: attribute, message: ProvidesDiagnostic.duplicateKey(key)))
                continue
            }
            calls.append("providers.provide(\(key)) { $0.\(identifier) }")
        }
        return calls
    }
}
