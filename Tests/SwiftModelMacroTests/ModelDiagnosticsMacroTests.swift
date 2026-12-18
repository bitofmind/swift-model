import Testing

// SwiftModelMacros is a host-only macro target; it is not compiled for cross-compilation
// targets like Android. Guard everything else so the target compiles as an empty stub there.
#if canImport(SwiftModelMacros)
import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import SwiftModelMacros
import MacroTesting

// `@Model` reports mistakes it can see in the declaration: a property wrapper it can't
// track (instead of the compiler's errors from inside the expansion), and an
// `onActivate` SwiftModel would never call.
@Suite(.macros([
    "Model": ModelMacro.self,
    "_ModelTracked": ModelTrackedMacro.self,
], record: .never))
struct ModelDiagnosticsMacroTests {
    @Test func dependencySuggestsModelDependency() {
        assertMacro {
            """
            @Model struct Player {
                @Dependency(\\.uuid) var uuid
            }
            """
        } diagnostics: {
            #"""
            @Model struct Player {
                @Dependency(\.uuid) var uuid
                ┬──────────────────
                ╰─ 🛑 @Dependency can't be used in a @Model: use @ModelDependency, which resolves the dependency from the model's own context (the overrides given to withAnchor or withDependencies)
            }
            """#
        }
    }

    @Test func propertyWrapperIsReported() {
        assertMacro {
            """
            @Model struct Player {
                @Published var score = 0
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @Published var score = 0
                ┬─────────
                ╰─ 🛑 @Published can't be used on a @Model property: @Model tracks the property itself. Store the value directly, or keep it in the view
            }
            """
        }
    }

    @Test func asyncOnActivateIsReported() {
        assertMacro {
            """
            @Model struct Player {
                func onActivate() async {}
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                func onActivate() async {}
                     ┬─────────
                     ╰─ ⚠️ This onActivate() is never called: SwiftModel calls an instance method 'func onActivate()' with no parameters that is neither async nor throws, and returns nothing. Start async work with node.task { } inside it
            }
            """
        } expansion: {
            """
            struct Player {
                func onActivate() async {}

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {

                }

                var _$modelContext: _ModelContext<Self> = .init()

                public nonisolated var _context: _ModelContextAccess<Self> {
                    _ModelContextAccess(_$modelContext)
                }

                public nonisolated mutating func _updateContext(_ update: _ModelContextUpdate<Self>) {
                    _$modelContext = update._$modelContext
                }
            }

            nonisolated extension Player: SwiftModel.Model {
            }

            nonisolated extension Player: @unchecked Sendable {
            }

            nonisolated extension Player: Identifiable {
            }

            nonisolated extension Player: CustomReflectable {
                public var customMirror: Mirror {
                    node.mirror(of: self, children: [])
                }
            }

            nonisolated extension Player: CustomStringConvertible, CustomDebugStringConvertible {
                public var description: String {
                    node.description(of: self)
                }
                public var debugDescription: String {
                    description
                }
            }
            """
        }
    }

    @Test func onActivateWithParametersIsReported() {
        assertMacro {
            """
            @Model struct Player {
                func onActivate(_ value: Int) {}
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                func onActivate(_ value: Int) {}
                     ┬─────────
                     ╰─ ⚠️ This onActivate() is never called: SwiftModel calls an instance method 'func onActivate()' with no parameters that is neither async nor throws, and returns nothing. Start async work with node.task { } inside it
            }
            """
        } expansion: {
            """
            struct Player {
                func onActivate(_ value: Int) {}

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {

                }

                var _$modelContext: _ModelContext<Self> = .init()

                public nonisolated var _context: _ModelContextAccess<Self> {
                    _ModelContextAccess(_$modelContext)
                }

                public nonisolated mutating func _updateContext(_ update: _ModelContextUpdate<Self>) {
                    _$modelContext = update._$modelContext
                }
            }

            nonisolated extension Player: SwiftModel.Model {
            }

            nonisolated extension Player: @unchecked Sendable {
            }

            nonisolated extension Player: Identifiable {
            }

            nonisolated extension Player: CustomReflectable {
                public var customMirror: Mirror {
                    node.mirror(of: self, children: [])
                }
            }

            nonisolated extension Player: CustomStringConvertible, CustomDebugStringConvertible {
                public var description: String {
                    node.description(of: self)
                }
                public var debugDescription: String {
                    description
                }
            }
            """
        }
    }

    @Test func misspelledOnActivateIsReported() {
        assertMacro {
            """
            @Model struct Player {
                func onActivated() {}
                func onactivate() {}
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                func onActivated() {}
                     ┬──────────
                     ╰─ ⚠️ 'onActivated' is never called by SwiftModel: did you mean 'func onActivate()'?
                func onactivate() {}
                     ┬─────────
                     ╰─ ⚠️ 'onactivate' is never called by SwiftModel: did you mean 'func onActivate()'?
            }
            """
        } expansion: {
            """
            struct Player {
                func onActivated() {}
                func onactivate() {}

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {

                }

                var _$modelContext: _ModelContext<Self> = .init()

                public nonisolated var _context: _ModelContextAccess<Self> {
                    _ModelContextAccess(_$modelContext)
                }

                public nonisolated mutating func _updateContext(_ update: _ModelContextUpdate<Self>) {
                    _$modelContext = update._$modelContext
                }
            }

            nonisolated extension Player: SwiftModel.Model {
            }

            nonisolated extension Player: @unchecked Sendable {
            }

            nonisolated extension Player: Identifiable {
            }

            nonisolated extension Player: CustomReflectable {
                public var customMirror: Mirror {
                    node.mirror(of: self, children: [])
                }
            }

            nonisolated extension Player: CustomStringConvertible, CustomDebugStringConvertible {
                public var description: String {
                    node.description(of: self)
                }
                public var debugDescription: String {
                    description
                }
            }
            """
        }
    }

    @Test func wellFormedOnActivateIsNotReported() {
        assertMacro {
            """
            @Model struct Player {
                func onActivate() {}
                func activate() {}
                func onActivate() -> Void {}
            }
            """
        } expansion: {
            """
            struct Player {
                func onActivate() {}
                func activate() {}
                func onActivate() -> Void {}

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {

                }

                var _$modelContext: _ModelContext<Self> = .init()

                public nonisolated var _context: _ModelContextAccess<Self> {
                    _ModelContextAccess(_$modelContext)
                }

                public nonisolated mutating func _updateContext(_ update: _ModelContextUpdate<Self>) {
                    _$modelContext = update._$modelContext
                }
            }

            nonisolated extension Player: SwiftModel.Model {
            }

            nonisolated extension Player: @unchecked Sendable {
            }

            nonisolated extension Player: Identifiable {
            }

            nonisolated extension Player: CustomReflectable {
                public var customMirror: Mirror {
                    node.mirror(of: self, children: [])
                }
            }

            nonisolated extension Player: CustomStringConvertible, CustomDebugStringConvertible {
                public var description: String {
                    node.description(of: self)
                }
                public var debugDescription: String {
                    description
                }
            }
            """
        }
    }
}
#endif
