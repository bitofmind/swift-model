import Testing
@testable import SwiftModel

// A `Reference` belongs to one context. Anchoring a model again, after its tree is gone, starts
// from a copy of its initial state, and what still points at the removed one stays removed.
struct ClaimOnceTests {
    @Test func aRootAnchoredAgainStartsOver() {
        let model = CoRoot(child: CoChild(value: 1), items: [CoItem(id: 1), CoItem(id: 2)])
        var handles: [CoRoot] = []
        for _ in 1...3 {
            let (live, anchor) = model.returningAnchor()
            #expect(live.child.value == 1 && live.items.map(\.value) == [0, 0])
            live.child.value += 1
            live.items[0].value = 5
            live.items.removeLast()
            #expect(live.child.value == 2 && live.child.context?.parent === live.context)
            #expect(live.items.map(\.value) == [5] && live.items[0].context?.parent === live.context)
            for old in handles {
                #expect(!old.node.isAlive && old.child.lifetime == .destructed)
            }
            withExtendedLifetime(anchor) {}
            handles.append(live)
        }
    }

    /// The identity stays with a model that is anchored again once removed (an undo relies on
    /// it).
    @Test func aModelAnchoredAgainKeepsItsIdentity() {
        let model = CoRoot(child: CoChild(value: 1))
        let id = model.modelID
        do {
            let (first, anchor) = model.returningAnchor()
            #expect(first.modelID == id)
            withExtendedLifetime(anchor) {}
        }
        let (second, anchor) = model.returningAnchor()
        #expect(second.modelID == id)
        withExtendedLifetime(anchor) {}
    }
}

@Model private struct CoRoot {
    var child: CoChild
    var items: [CoItem] = []
}

@Model private struct CoChild {
    var value: Int
}

@Model private struct CoItem {
    let id: Int
    var value = 0
}
