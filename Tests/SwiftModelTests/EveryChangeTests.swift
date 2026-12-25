#if canImport(Dispatch)
import ConcurrencyExtras
import Dispatch
import Testing
@testable import SwiftModel

/// `onChange`, `Observed` and `task(id:)` deliver every change by default, also when they read
/// a memoized value. A memoize no such observer reads keeps merging.
@Suite(.modelTesting(exhaustivity: .off))
struct EveryChangeTests {
    @Test func aPropertyDeliversEveryChange() async {
        let model = EveryChangeModel().withAnchor()
        let values = model.observe { $0.value }
        for _ in 0..<50 { model.value = 1; model.value = 0 }
        await settle()
        #expect(values.value == Array(repeating: [1, 0], count: 50).flatMap { $0 })
    }

    @Test func aMemoizeDeliversEveryChange() async {
        let model = EveryChangeModel().withAnchor()
        let values = model.observe { $0.doubled }
        for _ in 0..<50 { model.value = 1; model.value = 0 }
        await settle()
        #expect(values.value == Array(repeating: [2, 0], count: 50).flatMap { $0 })
    }

    @Test func aMemoizeReadingAMemoizeDeliversEveryChange() async {
        let model = EveryChangeModel().withAnchor()
        let values = model.observe { $0.doubledPlusOne }
        for _ in 0..<50 { model.value = 1; model.value = 0 }
        await settle()
        #expect(values.value == Array(repeating: [3, 1], count: 50).flatMap { $0 })
    }

    @Test func aTransactionDeliversOneChange() async {
        let model = EveryChangeModel().withAnchor()
        let values = model.observe { $0.doubled }
        let before = model.produced.value
        model.node.transaction { for i in 1...10 { model.value = i } }
        await settle()
        #expect(values.value == [20])
        #expect(model.produced.value == before + 1)
    }

    /// Nobody reads it, or only an observer that merges: no `produce()` on the writing thread.
    @Test(arguments: [false, true])
    func aMemoizeWithoutSuchAnObserverMerges(hasMergingObserver: Bool) async {
        let model = EveryChangeModel().withAnchor()
        #expect(model.doubled == 0)
        if hasMergingObserver { _ = model.observe(merging: true) { $0.doubled } }
        await settle()
        let before = model.produced.value
        let blocker = DispatchSemaphore(value: 0)
        backgroundCall { _ = blocker.wait(timeout: .now() + 10) }
        for i in 1...10 { model.value = i }
        #expect(model.produced.value == before)
        blocker.signal()
        await settle()
        #expect(model.doubled == 20)
    }

    @Test func aMemoizeMergesAgainOnceTheObserverIsGone() async {
        let model = EveryChangeModel().withAnchor()
        let observer = model.node.onChange(of: model.doubled, initial: false) { _, _ in }
        await settle()
        observer.cancel()
        await settle()
        let before = model.produced.value
        let blocker = DispatchSemaphore(value: 0)
        backgroundCall { _ = blocker.wait(timeout: .now() + 10) }
        for i in 1...10 { model.value = i }
        #expect(model.produced.value == before)
        blocker.signal()
        await settle()
    }
}

@Model private struct EveryChangeModel {
    var value = 0
    let produced = LockIsolated(0)
    var doubled: Int { node.memoize(for: "doubled") { produced.withValue { $0 += 1 }; return value * 2 } }
    var doubledPlusOne: Int { node.memoize(for: "doubledPlusOne") { doubled + 1 } }

    func observe(merging: Bool? = nil, _ read: @escaping @Sendable (Self) -> Int) -> LockIsolated<[Int]> {
        let values = LockIsolated<[Int]>([])
        if let merging {
            node.onChange(of: read(self), initial: false, coalesceUpdates: merging) { _, new in values.withValue { $0.append(new) } }
        } else {
            node.onChange(of: read(self), initial: false) { _, new in values.withValue { $0.append(new) } }
        }
        return values
    }
}
#endif
