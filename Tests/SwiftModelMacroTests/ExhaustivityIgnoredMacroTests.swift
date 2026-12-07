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
    "ModelRef": ModelRefMacro.self,
    "ModelDependency": ModelDependencyMacro.self,
    "_ModelIgnored": ModelIgnoredMacro.self,
    "Memoized": MemoizedMacro.self,
    "ExhaustivityIgnored": ExhaustivityIgnoredMacro.self,
], record: .never))
struct ExhaustivityIgnoredMacroTests {
    @Test func testIgnoredInModel() {
        assertMacro {
            """
            @Model struct Player {
                @ExhaustivityIgnored var log: [String] = []
                var count = 0
            }
            """
        } expansion: {
            #"""
            struct Player {
                var log: [String] {
                    @storageRestrictions(initializes: _$modelAccess)
                    init(newValue) {
                        _$modelAccess = _ModelAccessBox()
                        _ModelSourceBox<Self>._threadLocalStoreFirst(\.log, newValue)
                    }
                    _read {
                        yield _$modelSource[read: 0, access: _$modelAccess, get: {
                            $0.log
                        }, path: \_State.log]
                    }
                    nonmutating set {
                        _$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.log
                        }, set: {
                            $0.log = $1
                        }, path: \_State.log] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.log
                        }, set: {
                            $0.log = $1
                        }, path: \_State.log]
                    }
                }
                var count {
                    @storageRestrictions(initializes: _$modelSource)
                    init(newValue) {
                        _$modelSource = _ModelSourceBox<Self>._threadLocalStoreAndPop(\.count, newValue, Self._makeState)
                    }
                    _read {
                        yield _$modelSource[read: 1, access: _$modelAccess, get: {
                            $0.count
                        }, path: \_State.count]
                    }
                    nonmutating set {
                        _$modelSource[write: 1, access: _$modelAccess, get: {
                            $0.count
                        }, set: {
                            $0.count = $1
                        }, path: \_State.count] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[write: 1, access: _$modelAccess, get: {
                            $0.count
                        }, set: {
                            $0.count = $1
                        }, path: \_State.count]
                    }
                }

                public nonisolated func visit<V: ModelVisitor<Self>>(with visitor: inout ContainerVisitor<V>) {
                    visitor.visitStatically(statePath: \.log, visibility: .exhaustivityIgnored)
                    visitor.visitStatically(statePath: \.count)
                }

                public nonisolated struct _State: _ModelStateType {
                    var log: [String] = []
                    var count = 0
                    public static var _trackedPropertyCount: Int {
                        2
                    }
                    public static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] {
                        [\Self.log, \Self.count]
                    }
                }

                public typealias _ModelState = _State

                private nonisolated static func _makeState(from pending: PendingStorage<_State>) -> _State? {
                    _State(log: pending.value(for: \.log, default: []), count: pending.value(for: \.count, default: 0))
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

                private nonisolated var _$modelContext: ModelContext<Self> {
                    get {
                        ModelContext(_access: _$modelAccess, _source: _$modelSource)
                    }
                }

                public nonisolated var _context: ModelContextAccess<Self> {
                    ModelContextAccess(_$modelContext)
                }

                public nonisolated mutating func _updateContext(_ update: ModelContextUpdate<Self>) {
                    _$modelAccess = update._$modelContext._access
                    _$modelSource = update._$modelContext._source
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
                    node.mirror(of: self, children: [("log", log as Any), ("count", count as Any)])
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
            """#
        }
    }

    @Test func testNotInModel() {
        assertMacro {
            """
            struct Plain {
                @ExhaustivityIgnored var log: [String] = []
            }
            """
        } diagnostics: {
            """
            struct Plain {
                @ExhaustivityIgnored var log: [String] = []
                ┬───────────────────
                ╰─ 🛑 @ExhaustivityIgnored can only be applied to a stored property of a @Model struct
            }
            """
        }
    }

    @Test func testComputedProperty() {
        assertMacro {
            """
            @Model struct Player {
                @ExhaustivityIgnored var doubled: Int { 2 }
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ExhaustivityIgnored var doubled: Int { 2 }
                ┬───────────────────
                ╰─ 🛑 @ExhaustivityIgnored requires a stored 'var' instance property
            }
            """
        }
    }

    @Test func testLetProperty() {
        assertMacro {
            """
            @Model struct Player {
                @ExhaustivityIgnored let log = 0
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ExhaustivityIgnored let log = 0
                ┬───────────────────
                ╰─ 🛑 @ExhaustivityIgnored requires a stored 'var' instance property
            }
            """
        }
    }

    @Test func testWithModelRef() {
        assertMacro {
            """
            @Model struct Player {
                @ExhaustivityIgnored @ModelRef var hovered: Item?
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ExhaustivityIgnored @ModelRef var hovered: Item?
                ┬───────────────────
                ╰─ 🛑 @ExhaustivityIgnored cannot be combined with @ModelRef
            }
            """
        }
    }

    @Test func testWithModelDependency() {
        assertMacro {
            """
            @Model struct Player {
                @ExhaustivityIgnored @ModelDependency var client: Client
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ExhaustivityIgnored @ModelDependency var client: Client
                ┬───────────────────
                ╰─ 🛑 @ExhaustivityIgnored cannot be combined with @ModelDependency
            }
            """
        }
    }

    @Test func testWithModelIgnored() {
        assertMacro {
            """
            @Model struct Player {
                @ExhaustivityIgnored @_ModelIgnored var log = 0
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ExhaustivityIgnored @_ModelIgnored var log = 0
                ┬───────────────────
                ╰─ 🛑 @ExhaustivityIgnored cannot be combined with @_ModelIgnored
            }
            """
        }
    }

    @Test func testPrivateWarns() {
        assertMacro {
            """
            @Model struct Player {
                @ExhaustivityIgnored private var log = 0
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ExhaustivityIgnored private var log = 0
                ┬───────────────────
                ╰─ ⚠️ @ExhaustivityIgnored has no effect on a private property: exhaustivity already ignores it
            }
            """
        } expansion: {
            #"""
            struct Player {
                private var log {
                    @storageRestrictions(initializes: _$modelAccess, _$modelSource)
                    init(newValue) {
                        _$modelAccess = _ModelAccessBox()
                        _ModelSourceBox<Self>._threadLocalStoreFirst(\.log, newValue)
                        _$modelSource = ._popFromThreadLocal(Self._makeState)
                    }
                    _read {
                        yield _$modelSource[read: 0, access: _$modelAccess, get: {
                            $0.log
                        }, path: \_State.log]
                    }
                    nonmutating set {
                        _$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.log
                        }, set: {
                            $0.log = $1
                        }, path: \_State.log] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.log
                        }, set: {
                            $0.log = $1
                        }, path: \_State.log]
                    }
                }

                public nonisolated func visit<V: ModelVisitor<Self>>(with visitor: inout ContainerVisitor<V>) {
                    visitor.visitStatically(statePath: \.log, visibility: .private)
                }

                public nonisolated struct _State: _ModelStateType {
                    var log = 0
                    public static var _trackedPropertyCount: Int {
                        1
                    }
                    public static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] {
                        [\Self.log]
                    }
                }

                public typealias _ModelState = _State

                private nonisolated static func _makeState(from pending: PendingStorage<_State>) -> _State? {
                    _State(log: pending.value(for: \.log, default: 0))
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

                private nonisolated var _$modelContext: ModelContext<Self> {
                    get {
                        ModelContext(_access: _$modelAccess, _source: _$modelSource)
                    }
                }

                public nonisolated var _context: ModelContextAccess<Self> {
                    ModelContextAccess(_$modelContext)
                }

                public nonisolated mutating func _updateContext(_ update: ModelContextUpdate<Self>) {
                    _$modelAccess = update._$modelContext._access
                    _$modelSource = update._$modelContext._source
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
                    node.mirror(of: self, children: [("log", log as Any)])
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
            """#
        }
    }
}
#endif
