import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

private enum ModelRefDiagnostic: DiagnosticMessage {
    case requiresVar
    case requiresType

    var message: String {
        switch self {
        case .requiresVar: return "@ModelRef requires a stored 'var' instance property"
        case .requiresType: return "@ModelRef requires an explicit type annotation"
        }
    }

    var diagnosticID: MessageID { MessageID(domain: "SwiftModelMacros", id: "ModelRef.\(self)") }
    var severity: DiagnosticSeverity { .error }
}

/// `@ModelRef var x: T`: a reference to a model owned elsewhere.
///
/// - Inside a `@Model`, the `@Model` macro stores the property as `ModelRef<T>` in its state and
///   `@_ModelTracked` generates the accessors; this macro only adds the `$x` projection.
/// - Anywhere else (a plain struct, a `@ModelContainer`), it expands like a property wrapper:
///   private `_x: ModelRef<T>` storage, `init`/`get`/`set` accessors and `$x`.
public struct ModelRefMacro: AccessorMacro, PeerMacro {
    public static func expansion<C: MacroExpansionContext, D: DeclSyntaxProtocol>(
        of node: AttributeSyntax, providingAccessorsOf declaration: D, in context: C
    ) throws -> [AccessorDeclSyntax] {
        guard let property = declaration.as(VariableDeclSyntax.self),
              property.isValidForObservation, let identifier = property.identifier?.text,
              property.bindings.first?.typeAnnotation != nil else { return [] }
        if isInsideModel(context) { return [] }

        return [
            """
            @storageRestrictions(initializes: _\(raw: identifier))
            init(initialValue) {
                _\(raw: identifier) = SwiftModel.ModelRef(wrappedValue: initialValue)
            }
            """,
            """
            get { _\(raw: identifier).wrappedValue }
            """,
            """
            set { _\(raw: identifier).wrappedValue = newValue }
            """,
        ]
    }

    public static func expansion<C: MacroExpansionContext, D: DeclSyntaxProtocol>(
        of node: AttributeSyntax, providingPeersOf declaration: D, in context: C
    ) throws -> [DeclSyntax] {
        guard let property = declaration.as(VariableDeclSyntax.self),
              property.isValidForObservation, let identifier = property.identifier?.text else {
            context.diagnose(Diagnostic(node: node, message: ModelRefDiagnostic.requiresVar))
            return []
        }
        guard let type = property.bindings.first?.typeAnnotation?.type.trimmedDescription else {
            context.diagnose(Diagnostic(node: node, message: ModelRefDiagnostic.requiresType))
            return []
        }
        let access = property.isPublic ? "public " : ""
        let projection: DeclSyntax =
        """
        \(raw: access)var $\(raw: identifier): SwiftModel.ModelRef<\(raw: type)> {
            SwiftModel.ModelRef(wrappedValue: \(raw: identifier))
        }
        """
        if isInsideModel(context) { return [projection] }

        let storage: DeclSyntax = "private var _\(raw: identifier): SwiftModel.ModelRef<\(raw: type)>"
        return [storage, projection]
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
