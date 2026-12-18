import SwiftCompilerPlugin
import SwiftDiagnostics
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

/// Infers a type string from an initializer expression, or returns nil if type can't be inferred.
/// PascalCase function calls (e.g. `ChildModel()`) are treated as type constructors.
/// This fails for generic types like `LockIsolated(0)` — but those are typically `let` properties
/// with defaults, which are excluded from the generated init entirely.
private func inferType(from expr: ExprSyntax) -> String? {
    if expr.is(IntegerLiteralExprSyntax.self) { return "Int" }
    if expr.is(FloatLiteralExprSyntax.self) { return "Double" }
    if expr.is(BooleanLiteralExprSyntax.self) { return "Bool" }
    if expr.is(StringLiteralExprSyntax.self) { return "String" }
    if let call = expr.as(FunctionCallExprSyntax.self),
       let callee = call.calledExpression.as(DeclReferenceExprSyntax.self) {
        let name = callee.baseName.text
        if let first = name.first, first.isUppercase {
            return name
        }
    }
    return nil
}

/// Returns the default value string for a parameter, considering the type and initializer.
/// Optionals default to `nil` when no explicit initializer is provided (matching memberwise init).
private func defaultValue(typeAnnotation: TypeSyntax?, initExpr: String?) -> String? {
    if let initExpr { return initExpr }
    // Optional types (T?, Optional<T>) default to nil.
    if let type = typeAnnotation {
        if type.is(OptionalTypeSyntax.self) || type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self) {
            return "nil"
        }
        if let ident = type.as(IdentifierTypeSyntax.self), ident.name.text == "Optional" {
            return "nil"
        }
    }
    return nil
}

private enum ModelDiagnostic: DiagnosticMessage {
    case dependency
    case propertyWrapper(String)
    case onActivateShape
    case onActivateName(String)

    var message: String {
        switch self {
        case .dependency:
            return "@Dependency can't be used in a @Model: use @ModelDependency, which resolves the dependency from the model's own context (the overrides given to withAnchor or withDependencies)"
        case .propertyWrapper(let name):
            return "@\(name) can't be used on a @Model property: @Model tracks the property itself. Store the value directly, or keep it in the view"
        case .onActivateShape:
            return "This onActivate() is never called: SwiftModel calls an instance method 'func onActivate()' with no parameters that is neither async nor throws, and returns nothing. Start async work with node.task { } inside it"
        case .onActivateName(let name):
            return "'\(name)' is never called by SwiftModel: did you mean 'func onActivate()'?"
        }
    }

    var diagnosticID: MessageID {
        let id: String
        switch self {
        case .dependency: id = "dependency"
        case .propertyWrapper: id = "propertyWrapper"
        case .onActivateShape: id = "onActivateShape"
        case .onActivateName: id = "onActivateName"
        }
        return MessageID(domain: "SwiftModelMacros", id: "Model.\(id)")
    }

    var severity: DiagnosticSeverity {
        switch self {
        case .dependency, .propertyWrapper: return .error
        case .onActivateShape, .onActivateName: return .warning
        }
    }
}

/// Names close enough to `onActivate` to be a slip for it.
private let onActivateLookalikes: Set<String> = ["onactivated", "onactivation", "onactive", "didactivate"]

/// Warns about an `onActivate` that SwiftModel won't call: the wrong shape, or a near miss.
private func diagnoseOnActivate(in declaration: some DeclGroupSyntax, context: some MacroExpansionContext) {
    for member in declaration.memberBlock.members {
        guard let function = member.decl.as(FunctionDeclSyntax.self) else { continue }
        let name = function.name.text
        if name == "onActivate" {
            let signature = function.signature
            let isStatic = function.modifiers.contains { $0.name.tokenKind == .keyword(.static) }
            let returnsValue = signature.returnClause.map { clause in
                let type = clause.type.trimmedDescription
                return type != "Void" && type != "()"
            } ?? false
            if !signature.parameterClause.parameters.isEmpty || signature.effectSpecifiers?.asyncSpecifier != nil
                || signature.effectSpecifiers?.throwsClause != nil || isStatic || returnsValue {
                context.diagnose(Diagnostic(node: function.name, message: ModelDiagnostic.onActivateShape))
            }
        } else if name.lowercased() == "onactivate" || onActivateLookalikes.contains(name.lowercased()) {
            context.diagnose(Diagnostic(node: function.name, message: ModelDiagnostic.onActivateName(name)))
        }
    }
}

enum ModelMacroError: String, Error, CustomStringConvertible {
    case requiresStruct = "Requires type to be struct"
    case requiresStructOrEnum = "Requires type to be either struct or enum"

    var description: String { rawValue }
}

/// `@Model` macro — 16-byte layout with compiler-synthesized memberwise init.
///
/// Every `@Model` struct is exactly 16 bytes (two 8-byte stored properties):
///
/// ```swift
/// private var _$modelAccess: _ModelAccessBox                // 8 bytes
/// private var _$modelSource: _ModelSourceBox<Self>  // 8 bytes
/// ```
///
/// Both are `private` with defaults → they do NOT appear as parameters in the
/// compiler-synthesized memberwise init. Position-aware `@_ModelTracked` init
/// accessors on tracked properties use `initializes:` to set them during init.
/// The synthesized init is always visible to `#Preview`.
public struct ModelMacro { }

extension ModelMacro: ExtensionMacro {
    public static func expansion(
        of node: AttributeSyntax,
        attachedTo declaration: some DeclGroupSyntax,
        providingExtensionsOf type: some TypeSyntaxProtocol,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext) throws -> [ExtensionDeclSyntax] {
            guard let structDecl = declaration.as(StructDeclSyntax.self) else {
                return []
            }

            var extensions: [DeclSyntax] = []

            // When the real Swift compiler expands a macro, `protocols` contains only the
            // protocols from the macro's `conformances:` list that the type doesn't already
            // satisfy — including conformances declared in separate extensions elsewhere.
            // MacroTesting passes an empty array, so we fall back to checking the struct's
            // own inheritance clause in that case.
            let requestedProtocols = Set(protocols.map { $0.trimmedDescription })

            // Names written in the struct's own inheritance clause, reduced to their
            // trailing identifier so `SwiftModel.Model` and `@unchecked Sendable`
            // compare equal to `Model` / `Sendable`. Matching the identifier rather
            // than doing substring containment on the printed type also keeps
            // `ModelContainer` from being read as a `Model` conformance.
            let declaredNames = Set(
                structDecl.inheritanceClause?.inheritedTypes.compactMap {
                    $0.type.trailingIdentifier
                } ?? []
            )

            func isNeeded(_ name: String) -> Bool {
                if !requestedProtocols.isEmpty {
                    return requestedProtocols.contains(name)
                }
                // Fallback for MacroTesting (protocols is empty): check inheritance clause.
                return !declaredNames.contains(name)
            }

            func addConformance(_ name: String, qualifiedName: String? = nil) {
                if isNeeded(name) {
                    extensions.append(
                    """
                    nonisolated extension \(raw: type.trimmedDescription): \(raw: qualifiedName ?? name) {}
                    """)
                }
            }

            addConformance("Model", qualifiedName: "SwiftModel.Model")
            addConformance("Sendable", qualifiedName: "@unchecked Sendable")
            addConformance("Identifiable")

            let memberList = declaration.memberBlock.members.filter {
                $0.decl.isStoredProperty
            }

            let mirrorChildren = memberList.compactMap { member -> String? in
                guard let decl = member.decl.as(VariableDeclSyntax.self),
                      !decl.hasMacroApplication("ModelDependency"),
                      let identifier = decl.identifier else { return nil }

                if decl.isModelRef { return "(\"\(identifier)\", $\(identifier) as Any)" }
                return "(\"\(identifier)\", \(identifier) as Any)"
            }

            if isNeeded("CustomReflectable") {
                extensions.append(
                """
                nonisolated extension \(raw: type.trimmedDescription): \(raw: "CustomReflectable") {
                    public var customMirror: Mirror {
                        node.mirror(of: self, children: [\(raw: mirrorChildren.joined(separator: ", "))])
                    }
                }
                """)
            }

            let needsDescription = isNeeded("CustomStringConvertible")
            let needsDebugDescription = isNeeded("CustomDebugStringConvertible")
            if needsDescription || needsDebugDescription {
                let conformances = [
                    needsDescription ? "CustomStringConvertible" : nil,
                    needsDebugDescription ? "CustomDebugStringConvertible" : nil,
                ].compactMap { $0 }.joined(separator: ", ")
                // Use \n with explicit indentation so the multi-line description body
                // matches what a literal string interpolation would produce.
                let descriptionMember = "public var description: String {\n        node.description(of: self)\n    }"
                let debugDescriptionMember = "public var debugDescription: String { description }"
                let members = [
                    needsDescription ? descriptionMember : nil,
                    needsDebugDescription ? debugDescriptionMember : nil,
                ].compactMap { $0 }.joined(separator: "\n    ")
                extensions.append(
                """
                nonisolated extension \(raw: type.trimmedDescription): \(raw: conformances) {
                    \(raw: members)
                }
                """)
            }

            return extensions.map { $0.cast(ExtensionDeclSyntax.self) }
        }
}

extension ModelMacro: MemberMacro {
    // The `conformingTo:` overload is the one `MemberMacro` wants implemented; relying on
    // the default that forwards to the `conformingTo:`-less form is deprecated as of
    // swift-syntax 603. `protocols` is unused here — this macro's conformances are emitted
    // by the `ExtensionMacro` conformance above, which gets the same list.
    // (The parameter exists in swift-syntax 600 too, so this compiles across the range.)
    public static func expansion<Declaration: DeclGroupSyntax,
                                 Context: MacroExpansionContext>(
        of node: AttributeSyntax,
        providingMembersOf declaration: Declaration,
        conformingTo protocols: [TypeSyntax],
        in context: Context
    ) throws -> [DeclSyntax] {
        guard let structDecl = declaration.as(StructDeclSyntax.self) else {
            throw ModelMacroError.requiresStruct
        }
        diagnoseOnActivate(in: declaration, context: context)

        var result: [DeclSyntax] = []

        // All mutable tracked vars — both defaulted and non-defaulted.
        let trackedMutableVars = declaration.definedVariables.filter {
            $0.isValidForObservation && $0.isValid && !$0.isImmutable
        }

        // visit(with:): let-props → visitStatically(at: \.name) [M-level KeyPath]
        //               var-props → visitStatically(statePath: \.name) [_State-level WritableKeyPath]
        let visits = declaration.definedVariables.filter {
            !$0.isComputed && $0.isInstance && $0.isValid
        }.compactMap { member -> String? in
            guard let identifier = member.identifier else { return nil }
            if member.isImmutable {
                return "visitor.visitStatically(at: \\.\(identifier))"
            } else {
                var visibilityArg = member.isPrivateGetter ? ", visibility: .private" : ""
                if let excluded = member.macroApplicationAttribute("ModelExcluded") {
                    // The attribute's arguments are copied verbatim, so the flags (`.undo`, …)
                    // are type-checked by the compiler against `ModelExclusion`, not parsed here.
                    let arguments: String
                    if case .argumentList(let list)? = excluded.arguments, !list.isEmpty {
                        arguments = list.map { $0.expression.trimmedDescription }.joined(separator: ", ")
                    } else {
                        arguments = ".all"
                    }
                    visibilityArg = ", visibility: PropertyVisibility(isPrivate: \(member.isPrivateGetter), exclusions: [\(arguments)])"
                }
                if member.hasExistentialType && !member.isModelRef {
                    return "visitor.visitExistential(statePath: \\.\(identifier)\(visibilityArg))"
                }
                return "visitor.visitStatically(statePath: \\.\(identifier)\(visibilityArg))"
            }
        }

        // Diagnostics name a property by its index in visit order, looked up in the custom
        // mirror's children. The mirror also lists `@_ModelIgnored` stored properties, which
        // are not visited, so every property after one would get its predecessor's name. When
        // that can happen, emit the visited names in visit order instead.
        let hasIgnoredStoredProperty = declaration.definedVariables.contains {
            !$0.isComputed && $0.isInstance && $0.hasMacroApplication("_ModelIgnored")
        }
        if hasIgnoredStoredProperty {
            let names = declaration.definedVariables.filter {
                !$0.isComputed && $0.isInstance && $0.isValid
            }.compactMap { $0.identifier.map { "\"\($0)\"" } }
            result.append(
            """
            public nonisolated static var _visitedPropertyNames: [String]? { [\(raw: names.joined(separator: ", "))] }
            """
            )
        }

        // `@Provides` properties register themselves as providers of computed environment keys.
        let provideCalls = ProvidesMacro.provideCalls(for: declaration, in: context)
        if !provideCalls.isEmpty {
            result.append(
            """
            public nonisolated static func _provideValues(to providers: inout _ModelProviders<Self>) {
                \(raw: provideCalls.joined(separator: "\n"))
            }
            """
            )
        }

        result.append(
        """
        public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {
            \(raw: visits.joined(separator: "\n"))
        }
        """
        )

        let storedInstanceVariables = declaration.definedVariables.filter {
            $0.isValidForObservation && $0.isValid
        }

        let inheritanceClause = structDecl.inheritanceClause
        if let inheritedTypes = inheritanceClause?.inheritedTypes,
           inheritedTypes.contains(where: { inherited in inherited.type.trimmedDescription == "Equatable" || inherited.type.trimmedDescription == "Hashable" })
        {
            let equals: [String] = storedInstanceVariables.compactMap { member in
                if let identifier = member.identifier, member.isValid {
                    let name = member.isModelRef ? "$\(identifier)" : "\(identifier)"
                    return "lhs.\(name) == rhs.\(name)"
                } else {
                    return nil
                }
            }

            result.append(
            """
            public nonisolated static func ==(_ lhs: Self, _ rhs: Self) -> Bool {
                \(raw: equals.isEmpty ? "true" : equals.joined(separator: " && "))
            }
            """
            )
        }

        if let inheritedTypes = inheritanceClause?.inheritedTypes,
           inheritedTypes.contains(where: { inherited in inherited.type.trimmedDescription == "Hashable" })
        {
            let hashables: [String] = storedInstanceVariables.compactMap { member in
                if let identifier = member.identifier, member.isValid {
                    return "hasher.combine(\(member.isModelRef ? "$" : "")\(identifier))"
                } else {
                    return nil
                }
            }

            result.append(
            """
            nonisolated func hash(into hasher: inout Hasher) {
                \(raw: hashables.joined(separator: "\n"))
            }
            """
            )
        }

        // _State struct holds ALL tracked mutable properties (NOT Sendable — protected by lock).
        if !trackedMutableVars.isEmpty {
            let stateFields = trackedMutableVars.compactMap { member -> String? in
                guard let identifier = member.identifier,
                      let binding = member.bindings.first else { return nil }
                if member.isModelRef, let typeExpr = binding.typeAnnotation?.type.trimmedDescription {
                    // A reference is stored as an opaque `ModelRef`, so no child visiting,
                    // reconciling or freezing ever looks inside it.
                    let refType = "SwiftModel.ModelRef<\(typeExpr)>"
                    if let initExpr = binding.initializer?.value.trimmedDescription {
                        return "var \(identifier): \(refType) = SwiftModel.ModelRef(wrappedValue: \(initExpr))"
                    } else {
                        return "var \(identifier): \(refType)"
                    }
                }
                if let typeExpr = binding.typeAnnotation?.type.trimmedDescription {
                    if let initExpr = binding.initializer?.value.trimmedDescription {
                        return "var \(identifier): \(typeExpr) = \(initExpr)"
                    } else {
                        return "var \(identifier): \(typeExpr)"
                    }
                } else if let initExpr = binding.initializer?.value.trimmedDescription {
                    return "var \(identifier) = \(initExpr)"
                } else {
                    return nil
                }
            }

            // Tracked-property index table (framework-facing, `_`-prefixed, not API): a stable
            // zero-based index per `_State` field in declaration order, derived from the very
            // same list that produced `stateFields` so the index set is exactly the field set.
            // Computed rather than `static let`: `PartialKeyPath` is not `Sendable`, and Swift
            // forbids static stored properties in generic types (`_State` is generic whenever
            // the model — or a type enclosing it — is). `_trackedPropertyIndex(of:)` comes from
            // the `_ModelStateType` default, which scans this array. The accessors pass the same
            // declaration-order index (`@_ModelTracked(index, count:)`) as a literal to the
            // `_ModelSourceBox` read/write subscripts, and `Context` builds this array once per
            // context to map between the two (`trackedPath(_:)` / `trackedIndex(of:)`).
            let trackedKeyPaths = trackedMutableVars.compactMap { member -> String? in
                guard let identifier = member.identifier,
                      let binding = member.bindings.first,
                      binding.typeAnnotation != nil || binding.initializer != nil else { return nil }
                return "\\Self.\(identifier)"
            }

            // _State is public (required for public _ModelState typealias) but NOT Sendable —
            // protected by the framework's internal lock. Conforms to _ModelStateType to
            // provide synthetic keypath subscripts for modifyCallbacksStore observation.
            // nonisolated: opts out of the containing module's default actor isolation so that
            // SwiftModel's non-@MainActor framework code can access _State members via keypaths;
            // the static members below inherit that.
            result.append(
            """
            public nonisolated struct _State: _ModelStateType {
                \(raw: stateFields.joined(separator: "\n    "))
                public static var _trackedPropertyCount: Int {
                    \(raw: trackedKeyPaths.count)
                }
                public static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] {
                    [\(raw: trackedKeyPaths.joined(separator: ", "))]
                }
            }
            """)

            result.append("public typealias _ModelState = _State")

            // _makeState: builds _State from PendingStorage. Properties with a default value
            // fall back to that default; properties without one are *required* — if any is
            // still unassigned the factory returns nil (recording which one on the frame) and
            // the Reference keeps the frame open. That is the user-written-init case:
            // _$modelSource's default fires in Swift phase-1 init (before the init body), so
            // the body's assignments arrive afterwards via the setter and complete the frame.
            // No placeholder value is ever fabricated for an unassigned property — there is
            // no bit pattern that is valid for every type (an all-zero existential crashes on
            // its first copy).
            var requiredChecks: [String] = []
            let makeStateArgs = trackedMutableVars.compactMap { member -> String? in
                guard let identifier = member.identifier?.text,
                      let binding = member.bindings.first else { return nil }
                if let initExpr = binding.initializer?.value.trimmedDescription {
                    let defaultExpr = member.isModelRef ? "SwiftModel.ModelRef(wrappedValue: \(initExpr))" : initExpr
                    return "\(identifier): pending.value(for: \\.\(identifier), default: \(defaultExpr))"
                } else {
                    requiredChecks.append("pending.hasValue(for: \\.\(identifier))")
                    return "\(identifier): pending.value(for: \\.\(identifier))"
                }
            }
            let makeStateBody = makeStateArgs.joined(separator: ", ")
            if requiredChecks.isEmpty {
                result.append(
                """
                private nonisolated static func _makeState(from pending: PendingStorage<_State>) -> _State? {
                    _State(\(raw: makeStateBody))
                }
                """)
            } else {
                result.append(
                """
                private nonisolated static func _makeState(from pending: PendingStorage<_State>) -> _State? {
                    guard \(raw: requiredChecks.joined(separator: ", ")) else { return nil }
                    return _State(\(raw: makeStateBody))
                }
                """)
            }

            // _modelState: private computed property used only within this type.
            // Enables \Self._modelState inside _modelStateKeyPath (formed in concrete context).
            // Generic framework code accesses state via the _modelStateKeyPath value, not directly.
            result.append(
            """
            private nonisolated var _modelState: _State {
                get { _$modelSource._modelState }
                nonmutating set { _$modelSource._modelState = newValue }
            }
            """)

            // _$modelAccess: private with default — not a memberwise init parameter.
            // Overridden by first/only init accessor's `initializes: _$modelAccess`.
            result.append("private var _$modelAccess: _ModelAccessBox = _ModelAccessBox()")

            // _$modelSource: private with default — not a memberwise init parameter.
            // Default `._popFromThreadLocal(Self._makeState)` captures any thread-local entries
            // stored by init accessors, builds _State via the factory, and creates a Reference.
            // In the synthesized init, the last/only init accessor overrides this via
            // `initializes: _$modelSource` (so the default is NOT evaluated). In user-written
            // inits the default fires in the prologue, after all tracked-property defaults
            // (declaration order — macro-added members come last) and BEFORE the init body:
            // it captures the default-fired entries; body assignments then complete the
            // frame via the setter (`_writeDirect`), which builds `_State` once the last
            // required property lands. Verified orderings are pinned by
            // PendingConstructionBoundaryTests.
            result.append("private var _$modelSource: _ModelSourceBox<Self> = ._popFromThreadLocal(Self._makeState)")

            // No explicit init generated — the compiler-synthesized memberwise init is used.
            // Private stored properties (_$modelAccess, _$modelSource, _$privateN) are excluded
            // from the synthesized init parameters. Position-aware init accessors on tracked
            // properties use `initializes:` to set them during the synthesized init body.
            // This init is always visible to `#Preview` (no arm64 emit-module deferral).

            // _modelStateKeyPath: returns \Self._modelState formed in the concrete type's context
            // (direct dispatch), so keypath equality holds when composed generically in Context.
            result.append(
            """
            public nonisolated static var _modelStateKeyPath: WritableKeyPath<Self, _State> { \\Self._modelState }
            """)
        }

        // Computed _$modelContext: assembles a _ModelContext<Self> from the two stored properties.
        // For types with no tracked vars, it falls back to a simple stored context.
        if trackedMutableVars.isEmpty {
            result.append(
            """
            var _$modelContext: _ModelContext<Self> = .init()
            """)
        } else {
            result.append(
            """
            private nonisolated var _$modelContext: _ModelContext<Self> {
                get { _ModelContext(_access: _$modelAccess, _source: _$modelSource) }
            }
            """)
        }

        result.append(
        """
        public nonisolated var _context: _ModelContextAccess<Self> { _ModelContextAccess(_$modelContext) }
        """)

        // _updateContext: sets both stored props from the update token.
        if trackedMutableVars.isEmpty {
            result.append(
            """
            public nonisolated mutating func _updateContext(_ update: _ModelContextUpdate<Self>) {
                _$modelContext = update._$modelContext
            }
            """)
        } else {
            result.append(
            """
            public nonisolated mutating func _updateContext(_ update: _ModelContextUpdate<Self>) {
                _$modelAccess = update._$modelContext._access
                _$modelSource = update._$modelContext._source
            }
            """)
        }

        return result
    }
}

extension ModelMacro: MemberAttributeMacro {
    public static func expansion<
        Declaration: DeclGroupSyntax,
        MemberDeclaration: DeclSyntaxProtocol,
        Context: MacroExpansionContext
    >(
        of node: AttributeSyntax,
        attachedTo declaration: Declaration,
        providingAttributesFor member: MemberDeclaration,
        in context: Context
    ) throws -> [AttributeSyntax] {
        if let property = member.as(VariableDeclSyntax.self), let wrapper = property.unsupportedPropertyWrapper {
            let name = wrapper.attributeName.trimmedDescription
            let message: ModelDiagnostic = name == "Dependency" ? .dependency : .propertyWrapper(name)
            context.diagnose(Diagnostic(node: wrapper, message: message))
            return []
        }
        guard let property = member.as(VariableDeclSyntax.self),
              property.isValidForObservation,
              property.identifier != nil,
              !property.isImmutable,
              !property.hasMacroApplication("_ModelIgnored"),
              !property.hasMacroApplication("ModelDependency") else {
            return []
        }

        // Collect all tracked mutable vars to determine position.
        let trackedMutableVars = declaration.definedVariables.filter {
            $0.isValidForObservation && $0.isValid && !$0.isImmutable
        }
        let count = trackedMutableVars.count
        guard let index = trackedMutableVars.firstIndex(where: {
            $0.identifier?.text == property.identifier?.text
        }) else {
            return []
        }

        return ["@_ModelTracked(\(raw: index), count: \(raw: count))"]
    }
}
