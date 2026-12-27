import Foundation
import SwiftModel

// Each check exercises a code path that has broken on wasm32 before. It prints a line and
// exits non-zero on the first mismatch; a runtime trap fails the run too.
//
// Over-aligned key path indices: SwiftModel forms key paths in generic code whose subscript
// index used to embed the user's value type (`[_metadata: ContextStorage<V>]`,
// `[_preference: PreferenceStorage<V>]`, `[cursor: ContainerCursor<ID, …>]`). The Swift
// compiler misreads such an index when it is aligned beyond a pointer, which on wasm32 is
// any 8-byte-aligned type (`UInt64`, `Int64`, `Double`). That read back garbage or trapped
// with "null function" in `keypath_destroy`. See `OverAlignedKeyPathIndexTests`.

// Unbuffered, so a trap still shows every check that passed before it.
setvbuf(stdout, nil, _IONBF, 0)

nonisolated(unsafe) var failures = 0

func check<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected {
        print("ok   \(name)")
    } else {
        print("FAIL \(name): got \(actual), expected \(expected)")
        failures += 1
    }
}

extension LocalKeys {
    var smokeUInt64: LocalStorage<UInt64> { .init(defaultValue: 1) }
    var smokeInt64: LocalStorage<Int64> { .init(defaultValue: -2) }
    var smokeDouble: LocalStorage<Double> { .init(defaultValue: 3.5) }
}

extension EnvironmentKeys {
    var smokeEnvironmentDouble: EnvironmentStorage<Double> { .init(defaultValue: 4.5) }
}

extension PreferenceKeys {
    var smokeSum: PreferenceStorage<UInt64> {
        .init(defaultValue: 0, key: "smokeSum") { $0 += $1 }
    }
}

@Model
struct Row: Identifiable {
    let id: UInt64
    var count: Int = 0
}

@Model
struct Root {
    var rows: [Row] = [Row(id: 10), Row(id: 20)]
    var child: Row = Row(id: 99)

    var total: Int {
        node.memoize(for: "total") { rows.reduce(0) { $0 + $1.count } }
    }
}

// A child behind a protocol (`(any P)?`, an enum payload): opened at runtime and reached
// through generic key-path subscripts, the shape wasm32's 4-byte pointers have broken before.
protocol SmokeHook: Model {
    var count: Int { get nonmutating set }
}

@Model
struct HookRow: SmokeHook, Identifiable {
    let id: UInt64
    var count: Int = 0
}

@ModelContainer
enum HookSlot {
    case empty
    case hook(any SmokeHook)
}

@Model
struct HookHost {
    var hook: (any SmokeHook)? = nil
    var slot: HookSlot = .empty
    var hooks: [any SmokeHook] = []
    var byKey: [UInt64: any SmokeHook] = [:]
}

// References (`@ModelRef`, `ModelRef<V>`): found by runtime casts through optionals,
// existentials and collections, and compared by identity.
@Model
struct RefHost {
    @ModelRef var pointed: (any SmokeHook)? = nil
    @ModelRef var many: [HookRow] = []
    var slot: ModelRef<HookRow>? = nil
}

let root = Root().withAnchor()

check("LocalStorage<UInt64> default", root.node.local.smokeUInt64, 1)
root.node.local.smokeUInt64 = .max
check("LocalStorage<UInt64> write", root.node.local.smokeUInt64, .max)

check("LocalStorage<Int64> default", root.node.local.smokeInt64, -2)
root.node.local.smokeInt64 = .min
check("LocalStorage<Int64> write", root.node.local.smokeInt64, .min)

check("LocalStorage<Double> default", root.node.local.smokeDouble, 3.5)
root.node.local.smokeDouble = 7.25
check("LocalStorage<Double> write", root.node.local.smokeDouble, 7.25)

check("EnvironmentStorage<Double> inherited default", root.child.node.environment.smokeEnvironmentDouble, 4.5)
root.node.environment.smokeEnvironmentDouble = 8.75
check("EnvironmentStorage<Double> inherited write", root.child.node.environment.smokeEnvironmentDouble, 8.75)

root.node.setPreference(\.smokeSum, 5)
root.child.node.setPreference(\.smokeSum, 6)
check("PreferenceStorage<UInt64> aggregate", root.node.preference.smokeSum, 11)

check("[Row] with UInt64 ids", root.rows.map(\.id), [10, 20])
root.rows.append(Row(id: .max))
root.rows[2].count = 3
root.rows[0].count = 1
check("[Row] element write", root.rows.map(\.count), [1, 0, 3])
check("memoize over [Row]", root.total, 4)
root.rows.removeFirst()
check("[Row] remove", root.rows.map(\.id), [20, .max])
check("memoize after remove", root.total, 3)

let hookHost = HookHost().withAnchor()
hookHost.hook = HookRow(id: .max)
let firstHook = hookHost.hook as? HookRow
check("(any P)? child anchored", firstHook?.node.ifAlive { true } == true, true)
hookHost.hook?.count = 5
check("(any P)? child write", hookHost.hook?.count, 5)
hookHost.hook = HookRow(id: 7)
check("(any P)? replaced child removed", firstHook?.node.ifAlive { true } == nil, true)
hookHost.slot = .hook(HookRow(id: 8))
if case let .hook(slotHook) = hookHost.slot {
    check("enum payload child anchored", (slotHook as? HookRow)?.node.ifAlive { true } == true, true)
} else {
    check("enum payload child anchored", false, true)
}

hookHost.hooks = [HookRow(id: 1), HookRow(id: .max)]
hookHost.hooks.append(HookRow(id: 3))
check("[any P] elements anchored", hookHost.hooks.allSatisfy { ($0 as? HookRow)?.node.ifAlive { true } == true }, true)
let removedHook = hookHost.hooks.removeFirst() as? HookRow
check("[any P] removed element", removedHook?.node.ifAlive { true } == nil, true)
hookHost.hooks[0].count = 9
check("[any P] element write", hookHost.hooks.map(\.count), [9, 0])
hookHost.byKey[.max] = HookRow(id: 4)
check("[K: any P] value anchored", (hookHost.byKey[.max] as? HookRow)?.node.ifAlive { true } == true, true)

let refOwner = HookHost(hooks: [HookRow(id: .max), HookRow(id: 2)]).withAnchor()
let refHost = RefHost().withAnchor()
let pointedRow = refOwner.hooks[0] as? HookRow
refHost.pointed = pointedRow
refHost.many = refOwner.hooks.compactMap { $0 as? HookRow }
refHost.slot = ModelRef(refOwner.hooks[1] as! HookRow)
check("@ModelRef alive", refHost.$pointed.isAlive, true)
check("@ModelRef not a parent", pointedRow?.node.mapHierarchy(for: .parent) { $0 as? RefHost }.isEmpty, true)
check("ModelRef identity", refHost.$pointed.alive.map { ModelRef($0 as! HookRow) } == pointedRow.map { ModelRef($0) }, true)
refOwner.hooks.removeFirst()
check("@ModelRef removed with its owner", refHost.$pointed.isAlive, false)
check("@ModelRef collection keeps alive elements", refHost.$many.alive.map(\.id), [2])
check("ModelRef payload alive", refHost.slot?.isAlive, true)

if failures > 0 {
    print("wasm smoke: \(failures) check(s) failed")
    exit(1)
}
print("wasm smoke: all checks passed")
