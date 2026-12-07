import SwiftModel
import IdentifiedCollections

// MARK: - Simple counter

/// Minimal model: one Int property and one event. Used for activation, read, and write benchmarks.
@Model struct BenchCounter: Sendable {
    var count: Int = 0
    enum Event: Sendable { case increment }
}

// MARK: - List with children

/// Child model placed inside BenchList. Each instance is a separate context node.
@Model struct BenchItem: Sendable, Identifiable {
    let id: Int
    var value: Int = 0
    var label: String = ""
    enum Event: Sendable { case tapped }
}

/// Root model holding a wide array of children. Used for hierarchy activation/mutation benchmarks.
@Model struct BenchList: Sendable {
    var items: IdentifiedArrayOf<BenchItem> = []
    var selectedID: Int? = nil
    enum Event: Sendable { case selectionChanged(Int?) }
}

// MARK: - Parent / child pair

/// Used for event-dispatch and onChange benchmarks: child sends events, parent reacts.
@Model struct BenchParent: Sendable {
    var child: BenchChild = BenchChild()
    var count: Int = 0
    enum Event: Sendable { case childUpdated }

    func onActivate() {
        node.forEach(node.event(fromType: BenchChild.self)) { event, _ in
            count += 1
        }
    }
}

@Model struct BenchChild: Sendable {
    var value: Int = 0
    enum Event: Sendable { case updated }
}

// MARK: - Array list (Array<@Model>)

/// Root model holding a plain Swift Array of children.
/// `Array<BenchItem: @Model & Identifiable>` conforms to `ModelContainer` via the library's
/// `extension Array: ModelContainer where Element: ModelContainer & Identifiable`.
/// Uses the cursor-based `MutableCollection.visit` path with `shouldSkipElement` fast path.
@Model struct BenchArrayList: Sendable {
    var items: [BenchItem] = []
}

// MARK: - Existential collection ([any BenchItemProtocol])

protocol BenchItemProtocol: Model {}
extension BenchItem: BenchItemProtocol {}

@Model struct BenchExistentialList: Sendable {
    var items: [any BenchItemProtocol] = []
}

// MARK: - ContainerCollection (IdentifiedArray<@ModelContainer enum>)

/// A @ModelContainer enum whose cases hold @Model children.
/// Used to benchmark IdentifiedArray<BenchPath> — an IdentifiedArray of ModelContainer elements.
@ModelContainer enum BenchPath: Identifiable, Sendable {
    case item(BenchItem)
    case counter(BenchCounter)

    var id: Int {
        switch self {
        case .item(let m): return m.id
        case .counter: return -1
        }
    }
}

/// Root model holding a wide IdentifiedArray of BenchPath elements.
/// The IdentifiedArray is NOT itself ModelContainer — uses visitContainerCollection.
@Model struct BenchContainerList: Sendable {
    var paths: IdentifiedArrayOf<BenchPath> = []
}

// MARK: - onChange model

/// Reacts to its own counter changes via onChange. Used to benchmark the observation / coalescing path.
@Model struct BenchWatcher: Sendable {
    var trigger: Int = 0
    var reactionCount: Int = 0

    func onActivate() {
        node.onChange(of: trigger, initial: false) { _, _ in
            reactionCount += 1
        }
    }
}

// MARK: - Source-location keys

/// Memoize keys and keyed cancellables: a `@Memoized` property (keyed by its name), the
/// same memoize keyed by call site as the deprecated key-less `memoize { }` did, and keyed
/// cancellables, where a `FileAndLine` is hashed and compared per use.
@Model struct BenchSourceKeys {
    var value = 1

    @Memoized var doubled: Int {
        value * 2
    }

    var doubledByCallSite: Int {
        node.memoize(for: FileAndLine(fileID: #fileID, filePath: #filePath, line: #line, column: #column)) {
            value * 2
        }
    }

    /// Files `count` cancellables under distinct keys, like the per-row work of a large tree.
    func fileKeyed(_ count: Int) {
        for i in 0..<count {
            node.onCancel {}.cancel(for: i)
        }
    }

    /// Registers, keys by call site, and cancels the one before: `cancelInFlight()`.
    func restartInFlight() {
        node.onCancel {}.cancelInFlight()
    }

    func registerAndCancel() {
        node.onCancel {}.cancel()
    }
}

// MARK: - Shared observation keys

extension EnvironmentKeys {
    var benchMode: EnvironmentStorage<Int> { .init(defaultValue: 1) }
}

/// A row that reads the same environment key and memoize key as every other row,
/// the shape of a large editor timeline.
@Model struct BenchKeyRow: Identifiable {
    let id: Int
    var value = 0

    var mode: Int { node.environment.benchMode }

    var shifted: Int {
        node.memoize(for: "shifted") { value + 1 }
    }
}

@Model struct BenchKeyRoot {
    var rows: [BenchKeyRow]
    var tick = 0
}

// MARK: - Unobserved synthetic-path reads

extension PreferenceKeys {
    var benchTotal: PreferenceStorage<Int> { .init(defaultValue: 0, reduce: { $0 += $1 }) }
}

/// One level of a chain; the leaf reads an environment value (walking every ancestor),
/// a preference and `isAlive` with nothing observing.
@Model struct BenchChain {
    var child: BenchChain?
    var depth = 0

    func buildDown(_ levels: Int) -> BenchChain {
        BenchChain(child: levels > 0 ? buildDown(levels - 1) : nil, depth: levels)
    }

    var env: Int { node.environment.benchMode }
    var pref: Int { node.preference.benchTotal }
    var alive: Bool { node.isAlive }
}
