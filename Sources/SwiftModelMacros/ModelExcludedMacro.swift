import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

private enum ModelExcludedDiagnostic: DiagnosticMessage {
    case notInModel
    case requiresStoredVar
    case conflictsWith(String)
    case alreadyPrivate

    var message: String {
        switch self {
        case .notInModel:
            return "@ModelExcluded can only be applied to a stored property of a @Model struct"
        case .requiresStoredVar:
            return "@ModelExcluded requires a stored 'var' instance property"
        case .conflictsWith(let other):
            return "@ModelExcluded cannot be combined with @\(other)"
        case .alreadyPrivate:
            return "@ModelExcluded has no effect on a private property: exhaustivity already ignores it (name .undo or .modifications to exclude it from those)"
        }
    }

    var diagnosticID: MessageID {
        switch self {
        case .notInModel: return MessageID(domain: "SwiftModelMacros", id: "ModelExcluded.notInModel")
        case .requiresStoredVar: return MessageID(domain: "SwiftModelMacros", id: "ModelExcluded.requiresStoredVar")
        case .conflictsWith: return MessageID(domain: "SwiftModelMacros", id: "ModelExcluded.conflictsWith")
        case .alreadyPrivate: return MessageID(domain: "SwiftModelMacros", id: "ModelExcluded.alreadyPrivate")
        }
    }

    var severity: DiagnosticSeverity {
        switch self {
        case .alreadyPrivate: return .warning
        default: return .error
        }
    }
}

/// `@ModelExcluded var x`: a marker with no expansion of its own. `@Model` reads it when it
/// generates `visit(with:)` and copies the attribute's argument expressions verbatim into the
/// `visibility:` it hands each visitor (`exclusions: [.undo, .modifications]`, or `.all` for a
/// bare `@ModelExcluded`), the same per-property metadata path privacy uses. The macro never
/// interprets the flags; it only validates where the marker is written.
public struct ModelExcludedMacro: PeerMacro {
    public static func expansion<C: MacroExpansionContext, D: DeclSyntaxProtocol>(
        of node: AttributeSyntax, providingPeersOf declaration: D, in context: C
    ) throws -> [DeclSyntax] {
        func report(_ message: ModelExcludedDiagnostic) {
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
        // A private property is already exempt from exhaustivity only; `.undo` and
        // `.modifications` on it still mean something, so warn only when exhaustivity is all it covers.
        if property.isPrivateGetter {
            let flags: [String]
            if case .argumentList(let list)? = node.arguments {
                flags = list.map { $0.expression.trimmedDescription }
            } else {
                flags = []
            }
            if !flags.isEmpty, flags.allSatisfy({ $0 == ".exhaustivity" }) {
                report(.alreadyPrivate)
            }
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
