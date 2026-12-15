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
    "ModelContainer": ModelContainerMacro.self,
    "_ModelTracked": ModelTrackedMacro.self,
    "ModelRef": ModelRefMacro.self,
], record: .never))
struct ModelRefMacroTests {
    @Test func testModelRefInModel() {
        assertMacro {
            """
            @Model struct Hover {
                @ModelRef var hovered: (any Item)?
                var count = 0
            }
            """
        } expansion: {
            #"""
            struct Hover {
                var hovered: (any Item)? {
                    @storageRestrictions(initializes: _$modelAccess)
                    init(newValue) {
                        _$modelAccess = _ModelAccessBox()
                        _ModelSourceBox<Self>._threadLocalStoreFirst(\.hovered, SwiftModel.ModelRef(wrappedValue: newValue))
                    }
                    get {
                        _$modelSource[read: 0, access: _$modelAccess, get: {
                            $0.hovered
                        }, path: \_State.hovered].wrappedValue
                    }
                    nonmutating set {
                        _$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.hovered
                        }, set: {
                            $0.hovered = $1
                        }, path: \_State.hovered] = SwiftModel.ModelRef(wrappedValue: newValue)
                    }
                }

                var $hovered: SwiftModel.ModelRef<(any Item)?> {
                    SwiftModel.ModelRef(wrappedValue: hovered)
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

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {
                    visitor.visitStatically(statePath: \.hovered)
                    visitor.visitStatically(statePath: \.count)
                }

                public nonisolated struct _State: _ModelStateType {
                    var hovered: SwiftModel.ModelRef<(any Item)?>
                    var count = 0
                    public static var _trackedPropertyCount: Int {
                        2
                    }
                    public static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] {
                        [\Self.hovered, \Self.count]
                    }
                }

                public typealias _ModelState = _State

                private nonisolated static func _makeState(from pending: PendingStorage<_State>) -> _State? {
                    guard pending.hasValue(for: \.hovered) else {
                        return nil
                    }
                    return _State(hovered: pending.value(for: \.hovered), count: pending.value(for: \.count, default: 0))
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

            nonisolated extension Hover: SwiftModel.Model {
            }

            nonisolated extension Hover: @unchecked Sendable {
            }

            nonisolated extension Hover: Identifiable {
            }

            nonisolated extension Hover: CustomReflectable {
                public var customMirror: Mirror {
                    node.mirror(of: self, children: [("hovered", $hovered as Any), ("count", count as Any)])
                }
            }

            nonisolated extension Hover: CustomStringConvertible, CustomDebugStringConvertible {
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

    @Test func testModelRefInPlainStruct() {
        assertMacro {
            """
            struct Drag {
                @ModelRef var source: ItemModel?
            }
            """
        } expansion: {
            """
            struct Drag {
                var source: ItemModel? {
                    @storageRestrictions(initializes: _source)
                    init(initialValue) {
                        _source = SwiftModel.ModelRef(wrappedValue: initialValue)
                    }
                    get {
                        _source.wrappedValue
                    }
                    set {
                        _source.wrappedValue = newValue
                    }
                }

                private var _source: SwiftModel.ModelRef<ItemModel?>

                var $source: SwiftModel.ModelRef<ItemModel?> {
                    SwiftModel.ModelRef(wrappedValue: source)
                }
            }
            """
        }
    }

    @Test func testModelRefInModelContainer() {
        assertMacro {
            """
            @ModelContainer struct Selection {
                var owned: ItemModel
                @ModelRef var pointed: ItemModel? = nil
            }
            """
        } expansion: {
            #"""
            struct Selection {
                var owned: ItemModel
                var pointed: ItemModel? {
                    @storageRestrictions(initializes: _pointed)
                    init(initialValue) {
                        _pointed = SwiftModel.ModelRef(wrappedValue: initialValue)
                    }
                    get {
                        _pointed.wrappedValue
                    }
                    set {
                        _pointed.wrappedValue = newValue
                    }
                }

                private var _pointed: SwiftModel.ModelRef<ItemModel?>

                var $pointed: SwiftModel.ModelRef<ItemModel?> {
                    SwiftModel.ModelRef(wrappedValue: pointed)
                }
            }

            extension Selection: SwiftModel.ModelContainer {
                public func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {
                    visitor.visitStatically(at: \.owned)
                }
            }
            """#
        }
    }

    @Test func testModelRefRequiresType() {
        assertMacro {
            """
            struct Drag {
                @ModelRef var source = ItemModel()
            }
            """
        } diagnostics: {
            """
            struct Drag {
                @ModelRef var source = ItemModel()
                ┬────────
                ╰─ 🛑 @ModelRef requires an explicit type annotation
            }
            """
        }
    }
}
#endif
