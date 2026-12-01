import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

private enum MemoizedDiagnostic: DiagnosticMessage {
    case requiresComputedProperty
    case noEffects

    var message: String {
        switch self {
        case .requiresComputedProperty: return "@Memoized requires a read-only computed 'var' instance property"
        case .noEffects: return "@Memoized getters can't be 'async' or 'throws'"
        }
    }

    var diagnosticID: MessageID { MessageID(domain: "SwiftModelMacros", id: "Memoized.\(self)") }
    var severity: DiagnosticSeverity { .error }
}

/// `@Memoized var sorted: [Item] { items.sorted() }`: a computed property whose value is
/// cached by `node.memoize`, keyed by the property's name.
///
/// A body macro: on a property it applies to the getter (the form above), and it can also be
/// written on the getter (`var sorted: [Item] { @Memoized get { … } }`). The body becomes
/// `return node.memoize(for: SwiftModel._MemoizedKey("sorted")) { <original body> }`.
public struct MemoizedMacro: BodyMacro {
    public static func expansion(
        of node: AttributeSyntax,
        providingBodyFor declaration: some DeclSyntaxProtocol & WithOptionalCodeBlockSyntax,
        in context: some MacroExpansionContext
    ) throws -> [CodeBlockItemSyntax] {
        guard let body = declaration.body,
              let accessor = declaration.as(AccessorDeclSyntax.self),
              accessor.accessorSpecifier.tokenKind == .keyword(.get),
              let property = context.lexicalContext.first?.as(VariableDeclSyntax.self),
              property.bindingSpecifier.tokenKind == .keyword(.var),
              !property.modifiers.contains(where: { $0.name.tokenKind == .keyword(.static) || $0.name.tokenKind == .keyword(.class) }),
              property.bindings.count == 1,
              let name = property.bindings.first?.pattern.as(IdentifierPatternSyntax.self)?.identifier.trimmedDescription else {
            context.diagnose(Diagnostic(node: node, message: MemoizedDiagnostic.requiresComputedProperty))
            return []
        }
        if accessor.effectSpecifiers?.asyncSpecifier != nil || accessor.effectSpecifiers?.throwsClause != nil {
            context.diagnose(Diagnostic(node: node, message: MemoizedDiagnostic.noEffects))
            return []
        }

        // Re-indent the original statements one level inside the closure.
        let statements = CodeBlockItemListSyntax(body.statements.map {
            $0.with(\.leadingTrivia, .newline).with(\.trailingTrivia, [])
        })
        let closure = ClosureExprSyntax(statements: statements, rightBrace: .rightBraceToken(leadingTrivia: .newline))
        // `@Memoized(key: …, debug: …)` passes its arguments through to `memoize(for:debug:)`.
        let arguments = node.arguments?.as(LabeledExprListSyntax.self)
        func argument(_ label: String) -> String? {
            arguments?.first { $0.label?.text == label }?.expression.trimmedDescription
        }
        let key = argument("key") ?? "SwiftModel._MemoizedKey(\"\(name)\")"
        let debugArgument = argument("debug").map { ", debug: \($0)" } ?? ""
        return [
            """
            return node.memoize(for: \(raw: key)\(raw: debugArgument)) \(closure.formatted().as(ClosureExprSyntax.self) ?? closure)
            """
        ]
    }
}
