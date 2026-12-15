import Testing

// SwiftModelMacros is a host-only macro target; it is not compiled for cross-compilation
// targets like Android. Guard everything else so the target compiles as an empty stub there.
#if canImport(SwiftModelMacros)
import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import SwiftModelMacros
import MacroTesting

@Suite(.macros([
    "Model": ModelMacro.self,
    "_ModelTracked": ModelTrackedMacro.self,
    "_ModelIgnored": ModelIgnoredMacro.self,
    "ModelDependency": ModelDependencyMacro.self,
    "Provides": ProvidesMacro.self,
], record: .never))
struct ProvidesMacroTests {
    @Test func testStoredAndComputedProviders() {
        assertMacro {
            """
            @Model struct Editor {
                @Provides(\\.widthPerTime) var widthPerTime = 10.0
                var fieldEnd = 5.0
                @Provides(\\.fieldDuration) var fieldDuration: Double { fieldEnd }
            }
            """
        } expansion: {
            #"""
            struct Editor {
                var widthPerTime {
                    @storageRestrictions(initializes: _$modelAccess)
                    init(newValue) {
                        _$modelAccess = _ModelAccessBox()
                        _ModelSourceBox<Self>._threadLocalStoreFirst(\.widthPerTime, newValue)
                    }
                    _read {
                        yield _$modelSource[read: 0, access: _$modelAccess, get: {
                            $0.widthPerTime
                        }, path: \_State.widthPerTime]
                    }
                    nonmutating set {
                        _$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.widthPerTime
                        }, set: {
                            $0.widthPerTime = $1
                        }, path: \_State.widthPerTime] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.widthPerTime
                        }, set: {
                            $0.widthPerTime = $1
                        }, path: \_State.widthPerTime]
                    }
                }
                var fieldEnd {
                    @storageRestrictions(initializes: _$modelSource)
                    init(newValue) {
                        _$modelSource = _ModelSourceBox<Self>._threadLocalStoreAndPop(\.fieldEnd, newValue, Self._makeState)
                    }
                    _read {
                        yield _$modelSource[read: 1, access: _$modelAccess, get: {
                            $0.fieldEnd
                        }, path: \_State.fieldEnd]
                    }
                    nonmutating set {
                        _$modelSource[write: 1, access: _$modelAccess, get: {
                            $0.fieldEnd
                        }, set: {
                            $0.fieldEnd = $1
                        }, path: \_State.fieldEnd] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[write: 1, access: _$modelAccess, get: {
                            $0.fieldEnd
                        }, set: {
                            $0.fieldEnd = $1
                        }, path: \_State.fieldEnd]
                    }
                }
                var fieldDuration: Double { fieldEnd }

                public nonisolated static func _provideValues(to providers: inout _ModelProviders<Self>) {
                    providers.provide(\.widthPerTime) {
                        $0.widthPerTime
                    }
                    providers.provide(\.fieldDuration) {
                        $0.fieldDuration
                    }
                }

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {
                    visitor.visitStatically(statePath: \.widthPerTime)
                    visitor.visitStatically(statePath: \.fieldEnd)
                }

                public nonisolated struct _State: _ModelStateType {
                    var widthPerTime = 10.0
                    var fieldEnd = 5.0
                    public static var _trackedPropertyCount: Int {
                        2
                    }
                    public static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] {
                        [\Self.widthPerTime, \Self.fieldEnd]
                    }
                }

                public typealias _ModelState = _State

                private nonisolated static func _makeState(from pending: PendingStorage<_State>) -> _State? {
                    _State(widthPerTime: pending.value(for: \.widthPerTime, default: 10.0), fieldEnd: pending.value(for: \.fieldEnd, default: 5.0))
                }

                private nonisolated var _modelState: _State {
                    get {
                        _$modelSource._modelState
                    }
                    nonmutating set {
                        _$modelSource._modelState = newValue
                    }
                }

                private var _$modelAccess: _ModelAccessBox = _ModelAccessBox()

                private var _$modelSource: _ModelSourceBox<Self> = ._popFromThreadLocal(Self._makeState)

                public nonisolated static var _modelStateKeyPath: WritableKeyPath<Self, _State> {
                    \Self._modelState
                }

                private nonisolated var _$modelContext: _ModelContext<Self> {
                    get {
                        _ModelContext(_access: _$modelAccess, _source: _$modelSource)
                    }
                }

                public nonisolated var _context: _ModelContextAccess<Self> {
                    _ModelContextAccess(_$modelContext)
                }

                public nonisolated mutating func _updateContext(_ update: _ModelContextUpdate<Self>) {
                    _$modelAccess = update._$modelContext._access
                    _$modelSource = update._$modelContext._source
                }
            }

            nonisolated extension Editor: SwiftModel.Model {
            }

            nonisolated extension Editor: @unchecked Sendable {
            }

            nonisolated extension Editor: Identifiable {
            }

            nonisolated extension Editor: CustomReflectable {
                public var customMirror: Mirror {
                    node.mirror(of: self, children: [("widthPerTime", widthPerTime as Any), ("fieldEnd", fieldEnd as Any)])
                }
            }

            nonisolated extension Editor: CustomStringConvertible, CustomDebugStringConvertible {
                public var description: String {
                    node.description(of: self)
                }
                public var debugDescription: String {
                    description
                }
            }
            """#
        }
    }

    @Test func testDuplicateKey() {
        assertMacro {
            """
            @Model struct Editor {
                @Provides(\\.widthPerTime) var a = 1.0
                @Provides(\\.widthPerTime) var b = 2.0
            }
            """
        } diagnostics: {
            #"""
            @Model struct Editor {
                @Provides(\.widthPerTime) var a = 1.0
                @Provides(\.widthPerTime) var b = 2.0
                ┬────────────────────────
                ╰─ 🛑 \.widthPerTime is already provided by another property of this model
            }
            """#
        }
    }

    @Test func testNotInModel() {
        assertMacro {
            """
            struct Plain {
                @Provides(\\.widthPerTime) var a = 1.0
            }
            """
        } diagnostics: {
            #"""
            struct Plain {
                @Provides(\.widthPerTime) var a = 1.0
                ┬────────────────────────
                ╰─ 🛑 @Provides can only be applied to a property of a @Model struct
            }
            """#
        }
    }

    @Test func testStaticProperty() {
        assertMacro {
            """
            @Model struct Editor {
                @Provides(\\.widthPerTime) static var a = 1.0
            }
            """
        } diagnostics: {
            #"""
            @Model struct Editor {
                @Provides(\.widthPerTime) static var a = 1.0
                ┬────────────────────────
                ╰─ 🛑 @Provides requires a single instance property
            }
            """#
        }
    }

    @Test func testWithModelIgnored() {
        assertMacro {
            """
            @Model struct Editor {
                @Provides(\\.cache) @_ModelIgnored var cache = 0
            }
            """
        } diagnostics: {
            #"""
            @Model struct Editor {
                @Provides(\.cache) @_ModelIgnored var cache = 0
                ┬─────────────────
                ╰─ 🛑 @Provides cannot be combined with @_ModelIgnored
            }
            """#
        }
    }
}
#endif
