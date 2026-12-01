import Testing
import ConcurrencyExtras
@testable import SwiftModel

/// Counts how often a memoized body runs.
private final class RunCounter: Sendable {
    private let count = LockIsolated(0)
    var value: Int { count.value }
    func run() { count.withValue { $0 += 1 } }
}

@Model private struct MemoList {
    var items: [Int] = [3, 1, 2]
    var threshold = 0
    let sortRuns = RunCounter()
    let filterRuns = RunCounter()

    @Memoized var sorted: [Int] {
        sortRuns.run()
        return items.sorted()
    }

    // The getter form, and a second property with the same type and dependencies: the
    // key is the property, so the two never share a cache.
    var filtered: [Int] {
        @Memoized get {
            filterRuns.run()
            return items.filter { $0 > threshold }
        }
    }

    @Memoized var sortedAgain: [Int] {
        items.sorted { $0 > $1 }
    }
}

// Studio memoizes in protocol extensions (`extension Model { var timelineModel }`) and on
// properties with a setter (`get { node.memoize { … } } nonmutating set { … }`).
private protocol MemoNamed: Model {}

extension MemoNamed {
    @Memoized var memoTypeName: String {
        String(describing: Self.self)
    }
}

private enum MemoKey: Hashable, Sendable { case total }

@Model private struct MemoKeyed {
    var values = [1, 2, 3]
    let runs = RunCounter()

    @Memoized(key: MemoKey.total) var total: Int {
        runs.run()
        return values.reduce(0, +)
    }
}

@Model private struct MemoAdjustable: MemoNamed {
    var value = 1
    let getRuns = RunCounter()

    var adjusted: Int {
        @Memoized get {
            getRuns.run()
            return value + 1
        }
        nonmutating set { value = newValue - 1 }
    }
}

private final class DebugLines: TextOutputStream, Sendable {
    private let text = LockIsolated("")
    var value: String { text.value }
    func write(_ string: String) { text.withValue { $0 += string } }
}

// A macro argument is checked outside any instance, so it can't use `self`.
private let memoDebugLines = DebugLines()

@Model private struct MemoDebugged {
    var value = 1

    @Memoized(debug: DebugOptions(name: "doubledForDebugTest", printer: memoDebugLines)) var doubled: Int {
        value * 2
    }
}

@Suite(.modelTesting(exhaustivity: .off))
struct MemoizedAttributeTests {
    @Test func debugOptionsArePassedThrough() async {
        let model = MemoDebugged().withAnchor()
        #expect(model.doubled == 2)
        model.value = 2
        #expect(model.doubled == 4)
        await expect(memoDebugLines.value.contains("doubledForDebugTest"))
    }

    @Test func inAProtocolExtension() {
        let model = MemoAdjustable().withAnchor()
        #expect(model.memoTypeName == "MemoAdjustable")
        #expect(model.memoTypeName == "MemoAdjustable")
    }

    @Test func getterWithASetter() {
        let model = MemoAdjustable().withAnchor()
        #expect(model.adjusted == 2)
        #expect(model.adjusted == 2)
        #expect(model.getRuns.value == 1)
        model.adjusted = 10
        #expect(model.value == 9)
        #expect(model.adjusted == 10)
    }

    @Test func readsAreCached() {
        let list = MemoList().withAnchor()
        #expect(list.sorted == [1, 2, 3])
        #expect(list.sorted == [1, 2, 3])
        #expect(list.filtered == [3, 1, 2])
        #expect(list.filtered == [3, 1, 2])
        #expect(list.sortRuns.value == 1)
        #expect(list.filterRuns.value == 1)
    }

    @Test func aWriteToADependencyRecomputes() {
        let list = MemoList().withAnchor()
        #expect(list.sorted == [1, 2, 3])
        list.items.append(0)
        #expect(list.sorted == [0, 1, 2, 3])
        list.threshold = 1
        #expect(list.filtered == [3, 2])
    }

    @Test func eachPropertyHasItsOwnCache() {
        let list = MemoList().withAnchor()
        #expect(list.sorted == [1, 2, 3])
        #expect(list.sortedAgain == [3, 2, 1])
        #expect(list.sorted == [1, 2, 3])
    }

    @Test func doesNotShareACacheWithAnExplicitKey() {
        let list = MemoList().withAnchor()
        #expect(list.sorted == [1, 2, 3])
        let explicit = list.node.memoize(for: "sorted") { [0] }
        #expect(explicit == [0])
        #expect(list.sorted == [1, 2, 3])
    }

    @Test func customKeyCanBeReset() {
        let model = MemoKeyed().withAnchor()
        #expect(model.total == 6)
        #expect(model.total == 6)
        let runs = model.runs.value
        model.node.resetMemoization(for: MemoKey.total)
        #expect(model.total == 6)
        #expect(model.runs.value == runs + 1)
    }

    @Test func observersUpdate() async {
        let list = MemoList().withAnchor()
        let seen = LockIsolated<[[Int]]>([])
        list.node.forEach(Observed { list.sorted }) { value in seen.withValue { $0.append(value) } }
        await expect(seen.value == [[1, 2, 3]])
        list.items = [5, 4]
        await expect(seen.value.last == [4, 5])
    }

    @Test func unanchoredIsAPlainComputedProperty() {
        let list = MemoList()
        #expect(list.sorted == [1, 2, 3])
        #expect(list.filtered == [3, 1, 2])
    }
}
