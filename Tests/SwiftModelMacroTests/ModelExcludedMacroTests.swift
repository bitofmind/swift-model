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
    "ModelExcluded": ModelExcludedMacro.self,
], record: .never))
struct ModelExcludedMacroTests {
    @Test func testIgnoredInModel() {
        assertMacro {
            """
            @Model struct Player {
                @ModelExcluded var log: [String] = []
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

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {
                    visitor.visitStatically(statePath: \.log, visibility: PropertyVisibility(isPrivate: false, exclusions: [.all]))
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
                @ModelExcluded var log: [String] = []
            }
            """
        } diagnostics: {
            """
            struct Plain {
                @ModelExcluded var log: [String] = []
                ┬─────────────
                ╰─ 🛑 @ModelExcluded can only be applied to a stored property of a @Model struct
            }
            """
        }
    }

    @Test func testComputedProperty() {
        assertMacro {
            """
            @Model struct Player {
                @ModelExcluded var doubled: Int { 2 }
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ModelExcluded var doubled: Int { 2 }
                ┬─────────────
                ╰─ 🛑 @ModelExcluded requires a stored 'var' instance property
            }
            """
        }
    }

    @Test func testLetProperty() {
        assertMacro {
            """
            @Model struct Player {
                @ModelExcluded let log = 0
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ModelExcluded let log = 0
                ┬─────────────
                ╰─ 🛑 @ModelExcluded requires a stored 'var' instance property
            }
            """
        }
    }

    @Test func testWithModelRef() {
        assertMacro {
            """
            @Model struct Player {
                @ModelExcluded @ModelRef var hovered: Item?
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ModelExcluded @ModelRef var hovered: Item?
                ┬─────────────
                ╰─ 🛑 @ModelExcluded cannot be combined with @ModelRef
            }
            """
        }
    }

    @Test func testWithModelDependency() {
        assertMacro {
            """
            @Model struct Player {
                @ModelExcluded @ModelDependency var client: Client
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ModelExcluded @ModelDependency var client: Client
                ┬─────────────
                ╰─ 🛑 @ModelExcluded cannot be combined with @ModelDependency
            }
            """
        }
    }

    @Test func testWithModelIgnored() {
        assertMacro {
            """
            @Model struct Player {
                @ModelExcluded @_ModelIgnored var log = 0
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ModelExcluded @_ModelIgnored var log = 0
                ┬─────────────
                ╰─ 🛑 @ModelExcluded cannot be combined with @_ModelIgnored
            }
            """
        }
    }

    @Test func testPrivateWarns() {
        assertMacro {
            """
            @Model struct Player {
                @ModelExcluded(.exhaustivity) private var log = 0
            }
            """
        } diagnostics: {
            """
            @Model struct Player {
                @ModelExcluded(.exhaustivity) private var log = 0
                ┬────────────────────────────
                ╰─ ⚠️ @ModelExcluded has no effect on a private property: exhaustivity already ignores it (name .undo or .modifications to exclude it from those)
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

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {
                    visitor.visitStatically(statePath: \.log, visibility: PropertyVisibility(isPrivate: true, exclusions: [.exhaustivity]))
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

    @Test func testNamedFlagsAreCopiedVerbatim() {
        assertMacro {
            """
            @Model struct Player {
                @ModelExcluded(.undo, .modifications) var scroll = 0
                @ModelExcluded(.exhaustivity) var log = 0
                var count = 0
            }
            """
        } expansion: {
            #"""
            struct Player {
                var scroll {
                    @storageRestrictions(initializes: _$modelAccess)
                    init(newValue) {
                        _$modelAccess = _ModelAccessBox()
                        _ModelSourceBox<Self>._threadLocalStoreFirst(\.scroll, newValue)
                    }
                    _read {
                        yield _$modelSource[read: 0, access: _$modelAccess, get: {
                            $0.scroll
                        }, path: \_State.scroll]
                    }
                    nonmutating set {
                        _$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.scroll
                        }, set: {
                            $0.scroll = $1
                        }, path: \_State.scroll] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.scroll
                        }, set: {
                            $0.scroll = $1
                        }, path: \_State.scroll]
                    }
                }
                var log {
                    @storageRestrictions(initializes: _$private1)
                    init(newValue) {
                        _$private1 = ()
                        _ModelSourceBox<Self>._threadLocalStoreOrLatest(\.log, newValue)
                    }
                    _read {
                        yield _$modelSource[read: 1, access: _$modelAccess, get: {
                            $0.log
                        }, path: \_State.log]
                    }
                    nonmutating set {
                        _$modelSource[write: 1, access: _$modelAccess, get: {
                            $0.log
                        }, set: {
                            $0.log = $1
                        }, path: \_State.log] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[write: 1, access: _$modelAccess, get: {
                            $0.log
                        }, set: {
                            $0.log = $1
                        }, path: \_State.log]
                    }
                }

                var _$private1: Void
                var count {
                    @storageRestrictions(initializes: _$modelSource)
                    init(newValue) {
                        _$modelSource = _ModelSourceBox<Self>._threadLocalStoreAndPop(\.count, newValue, Self._makeState)
                    }
                    _read {
                        yield _$modelSource[read: 2, access: _$modelAccess, get: {
                            $0.count
                        }, path: \_State.count]
                    }
                    nonmutating set {
                        _$modelSource[write: 2, access: _$modelAccess, get: {
                            $0.count
                        }, set: {
                            $0.count = $1
                        }, path: \_State.count] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[write: 2, access: _$modelAccess, get: {
                            $0.count
                        }, set: {
                            $0.count = $1
                        }, path: \_State.count]
                    }
                }

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {
                    visitor.visitStatically(statePath: \.scroll, visibility: PropertyVisibility(isPrivate: false, exclusions: [.undo, .modifications]))
                    visitor.visitStatically(statePath: \.log, visibility: PropertyVisibility(isPrivate: false, exclusions: [.exhaustivity]))
                    visitor.visitStatically(statePath: \.count)
                }

                public nonisolated struct _State: _ModelStateType {
                    var scroll = 0
                    var log = 0
                    var count = 0
                    public static var _trackedPropertyCount: Int {
                        3
                    }
                    public static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] {
                        [\Self.scroll, \Self.log, \Self.count]
                    }
                }

                public typealias _ModelState = _State

                private nonisolated static func _makeState(from pending: PendingStorage<_State>) -> _State? {
                    _State(scroll: pending.value(for: \.scroll, default: 0), log: pending.value(for: \.log, default: 0), count: pending.value(for: \.count, default: 0))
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

            nonisolated extension Player: SwiftModel.Model {
            }

            nonisolated extension Player: @unchecked Sendable {
            }

            nonisolated extension Player: Identifiable {
            }

            nonisolated extension Player: CustomReflectable {
                public var customMirror: Mirror {
                    node.mirror(of: self, children: [("scroll", scroll as Any), ("log", log as Any), ("count", count as Any)])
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

    @Test func testPrivateWithOtherSystemsDoesNotWarn() {
        assertMacro {
            """
            @Model struct Player {
                @ModelExcluded(.undo) private var cache = 0
            }
            """
        } expansion: {
            #"""
            struct Player {
                private var cache {
                    @storageRestrictions(initializes: _$modelAccess, _$modelSource)
                    init(newValue) {
                        _$modelAccess = _ModelAccessBox()
                        _ModelSourceBox<Self>._threadLocalStoreFirst(\.cache, newValue)
                        _$modelSource = ._popFromThreadLocal(Self._makeState)
                    }
                    _read {
                        yield _$modelSource[read: 0, access: _$modelAccess, get: {
                            $0.cache
                        }, path: \_State.cache]
                    }
                    nonmutating set {
                        _$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.cache
                        }, set: {
                            $0.cache = $1
                        }, path: \_State.cache] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[write: 0, access: _$modelAccess, get: {
                            $0.cache
                        }, set: {
                            $0.cache = $1
                        }, path: \_State.cache]
                    }
                }

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {
                    visitor.visitStatically(statePath: \.cache, visibility: PropertyVisibility(isPrivate: true, exclusions: [.undo]))
                }

                public nonisolated struct _State: _ModelStateType {
                    var cache = 0
                    public static var _trackedPropertyCount: Int {
                        1
                    }
                    public static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] {
                        [\Self.cache]
                    }
                }

                public typealias _ModelState = _State

                private nonisolated static func _makeState(from pending: PendingStorage<_State>) -> _State? {
                    _State(cache: pending.value(for: \.cache, default: 0))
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

            nonisolated extension Player: SwiftModel.Model {
            }

            nonisolated extension Player: @unchecked Sendable {
            }

            nonisolated extension Player: Identifiable {
            }

            nonisolated extension Player: CustomReflectable {
                public var customMirror: Mirror {
                    node.mirror(of: self, children: [("cache", cache as Any)])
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

    @Test func testExistentialProperty() {
        assertMacro {
            """
            protocol P: Model {}
            @Model struct Holder {
                @ModelExcluded(.undo) var child: (any P)? = nil
            }
            """
        } expansion: {
            #"""
            protocol P: Model {}
            struct Holder {
                var child: (any P)? {
                    @storageRestrictions(initializes: _$modelAccess, _$modelSource)
                    init(newValue) {
                        _$modelAccess = _ModelAccessBox()
                        _ModelSourceBox<Self>._threadLocalStoreFirst(\.child, newValue)
                        _$modelSource = ._popFromThreadLocal(Self._makeState)
                    }
                    _read {
                        yield _$modelSource[existentialRead: 0, access: _$modelAccess, get: {
                            $0.child
                        }, path: \_State.child]
                    }
                    nonmutating set {
                        _$modelSource[existentialWrite: 0, access: _$modelAccess, get: {
                            $0.child
                        }, set: {
                            $0.child = $1
                        }, path: \_State.child] = newValue
                    }
                    nonmutating _modify {
                        yield &_$modelSource[existentialWrite: 0, access: _$modelAccess, get: {
                            $0.child
                        }, set: {
                            $0.child = $1
                        }, path: \_State.child]
                    }
                }

                public nonisolated func visit<V: _ModelVisitor<Self>>(with visitor: inout _ContainerVisitor<V>) {
                    visitor.visitExistential(statePath: \.child, visibility: PropertyVisibility(isPrivate: false, exclusions: [.undo]))
                }

                public nonisolated struct _State: _ModelStateType {
                    var child: (any P)? = nil
                    public static var _trackedPropertyCount: Int {
                        1
                    }
                    public static var _trackedPropertyKeyPaths: [PartialKeyPath<Self>] {
                        [\Self.child]
                    }
                }

                public typealias _ModelState = _State

                private nonisolated static func _makeState(from pending: PendingStorage<_State>) -> _State? {
                    _State(child: pending.value(for: \.child, default: nil))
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

            nonisolated extension Holder: SwiftModel.Model {
            }

            nonisolated extension Holder: @unchecked Sendable {
            }

            nonisolated extension Holder: Identifiable {
            }

            nonisolated extension Holder: CustomReflectable {
                public var customMirror: Mirror {
                    node.mirror(of: self, children: [("child", child as Any)])
                }
            }

            nonisolated extension Holder: CustomStringConvertible, CustomDebugStringConvertible {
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
