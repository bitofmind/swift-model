import Testing
import IssueReporting
@testable import SwiftModel

// A write that stores a removed model is reported and leaves the property as it was. It must
// leave nothing else behind either: a new model in the rejected value must not be registered
// as a child, or it is never activated and the next write removes it.
@Suite(.modelTesting(exhaustivity: .off))
struct RejectedWriteTests {
    /// `store` writes models to one property, `stored` reads their ids back.
    private func check(_ host: RwHost, store: (RwHost, [RwItem]) -> Void, stored: (RwHost) -> [Int]) {
        for removedFirst in [true, false] {
            let removed = RwItem(id: 1)
            let kept = RwItem(id: 2)
            store(host, [removed, kept])
            store(host, [kept])
            #expect(removed.lifetime == .destructed)
            #expect(stored(host) == [2])

            let new = RwItem(id: 3)
            #expect(rejects { store(host, removedFirst ? [removed, new] : [new, removed]) })
            #expect(stored(host) == [2])
            #expect(kept.lifetime == .active)
            #expect(new.lifetime == .initial)

            // An unrelated write must not remove the model that was never stored.
            store(host, [])
            #expect(new.lifetime == .initial)
            store(host, [new])
            #expect(stored(host) == [3])
            #expect(new.lifetime == .active)
            #expect(new.activations == 1)

            // The same when the next write stores it, with nothing in between.
            let next = RwItem(id: 4)
            #expect(rejects { store(host, removedFirst ? [removed, next] : [next, removed]) })
            store(host, [next])
            #expect(stored(host) == [4])
            #expect(next.lifetime == .active)
            #expect(next.activations == 1)
            store(host, [])
        }
    }

    @Test func modelCollection() {
        check(RwHost().withAnchor(), store: { $0.items = $1 }, stored: { $0.items.map(\.id) })
    }

    @Test func containerCollection() {
        check(RwHost().withAnchor(), store: { $0.slots = ContiguousArray($1.map(RwSlot.item)) }, stored: { $0.slots.map(\.id) })
    }

    @Test func container() {
        check(RwHost().withAnchor(), store: { $0.pair = RwPair(first: $1.first, second: $1.dropFirst().first) }, stored: { [$0.pair.first, $0.pair.second].compactMap { $0?.id } })
    }

    @Test func existentialCollection() {
        check(RwHost().withAnchor(), store: { $0.existentials = $1 }, stored: { $0.existentials.map { ($0 as! RwItem).id } })
    }

    /// A removed model can't come back inside a new one either, at any depth.
    @Test(arguments: [1, 2, 3]) func removedModelInsideANewOne(depth: Int) {
        let host = RwHost().withAnchor()
        let removed = RwItem(id: 1)
        host.items = [removed]
        host.items = []
        #expect(removed.lifetime == .destructed)

        func holder() -> RwItem {
            (1...depth).reduce(removed) { inner, level in RwItem(id: 100 + level, children: [inner]) }
        }
        let new = RwItem(id: 2)
        #expect(rejects { host.items = [new, holder()] })
        #expect(rejects { host.slots = [.item(new), .item(holder())] })
        #expect(rejects { host.pair = RwPair(first: new, second: holder()) })
        #expect(rejects { host.existentials = [new, holder()] })
        #expect(rejects { host.single = holder() })
        #expect(removed.lifetime == .destructed)
        #expect(host.items.isEmpty && host.slots.isEmpty && host.pair.first == nil && host.existentials.isEmpty)
        #expect(host.single.id == 0)

        host.items = [new]
        #expect(new.lifetime == .active)
        #expect(new.activations == 1)
    }

    /// Living models inside a new one are fine, new or already in the tree.
    @Test func livingModelsInsideANewOne() {
        let host = RwHost().withAnchor()
        let item = RwItem(id: 2, children: [RwItem(id: 3, children: [RwItem(id: 4)])])
        #expect(!rejects { host.items = [item] })
        #expect(item.children.first?.children.first?.lifetime == .active)
    }

    /// The same new model twice, and two with the same id, still make one child.
    @Test func duplicatesInAnAcceptedWrite() {
        let host = RwHost().withAnchor()
        let new = RwItem(id: 1)
        withIssueReporters([]) { host.items = [new, new, RwItem(id: 1)] }
        #expect(host.items.map(\.id) == [1, 1, 1])
        #expect(new.lifetime == .active)
        #expect(new.activations == 1)
        #expect(Set(host.items.map { ObjectIdentifier($0.context!) }).count == 1)
    }

    private func rejects(_ write: () -> Void) -> Bool {
        let reporter = CapturingIssueReporter()
        withIssueReporters([reporter]) { write() }
        return reporter.messages.contains { $0.contains("can't come alive again") }
    }
}

private protocol RwExistential: Model {}

@Model private struct RwItem: RwExistential, Identifiable {
    let id: Int
    var children: [RwItem] = []
    var activations = 0

    func onActivate() { activations += 1 }
}

@ModelContainer private enum RwSlot: Identifiable, Sendable {
    case item(RwItem)

    var id: Int {
        switch self {
        case let .item(item): item.id
        }
    }
}

@ModelContainer private struct RwPair {
    var first: RwItem?
    var second: RwItem?
}

@Model private struct RwHost {
    var single = RwItem(id: 0)
    var items: [RwItem] = []
    var slots: ContiguousArray<RwSlot> = []
    var pair = RwPair(first: nil, second: nil)
    var existentials: [any RwExistential] = []
}
