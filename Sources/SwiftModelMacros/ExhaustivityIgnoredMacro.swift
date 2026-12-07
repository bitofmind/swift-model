import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

private enum ExhaustivityIgnoredDiagnostic: DiagnosticMessage {
    case notInModel
    case requiresStoredVar
    case conflictsWith(String)
    case alreadyPrivate

    var message: String {
        switch self {
        case .notInModel:
            return "@ExhaustivityIgnored can only be applied to a stored property of a @Model struct"
        case .requiresStoredVar:
            return "@ExhaustivityIgnored requires a stored 'var' instance property"
        case .conflictsWith(let other):
            return "@ExhaustivityIgnored cannot be combined with @\(other)"
        case .alreadyPrivate:
            return "@ExhaustivityIgnored has no effect on a private property: exhaustivity already ignores it"
        }
    }

    var diagnosticID: MessageID {
        switch self {
        case .notInModel: return MessageID(domain: "SwiftModelMacros", id: "ExhaustivityIgnored.notInModel")
        case .requiresStoredVar: return MessageID(domain: "SwiftModelMacros", id: "ExhaustivityIgnored.requiresStoredVar")
        case .conflictsWith: return MessageID(domain: "SwiftModelMacros", id: "ExhaustivityIgnored.conflictsWith")
        case .alreadyPrivate: return MessageID(domain: "SwiftModelMacros", id: "ExhaustivityIgnored.alreadyPrivate")
        }
    }

    var severity: DiagnosticSeverity {
        switch self {
        case .alreadyPrivate: return .warning
        default: return .error
        }
    }
}

/// `@ExhaustivityIgnored var x`: a marker with no expansion of its own. `@Model` reads it
/// when it generates `visit(with:)` and tells the visitor the property is
/// `.exhaustivityIgnored`, the same per-property metadata path privacy uses. This macro only
/// validates where the marker is written.
public struct ExhaustivityIgnoredMacro: PeerMacro {
    public static func expansion<C: MacroExpansionContext, D: DeclSyntaxProtocol>(
        of node: AttributeSyntax, providingPeersOf declaration: D, in context: C
    ) throws -> [DeclSyntax] {
        func report(_ message: ExhaustivityIgnoredDiagnostic) {
            context.diagnose(Diagnostic(node: node, message: message))
        }

        guard isInsideModel(context) else {
            report(.notInModel)
            return []
        }
        guard let property = declaration.as(VariableDeclSyntax.self),
              property.isInstance, !property.isComputed, !property.isImmutable,
              property.identifier != nil else {
            report(.requiresStoredVar)
            return []
        }
        for other in ["ModelRef", "ModelDependency", "_ModelIgnored", "ModelIgnored"] where property.hasMacroApplication(other) {
            report(.conflictsWith(other))
            return []
        }
        if property.isPrivateGetter {
            report(.alreadyPrivate)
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
}
