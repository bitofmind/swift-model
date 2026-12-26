import Testing
import Dependencies
@testable import SwiftModel

// One model value used by several trees, one after another or at once: a dependency's
// `static let testValue` while tests run, or a store a test injects in two trees. Each tree gets
// the model as it was made, with children of its own.
struct ModelInSeveralTreesTests {
    static let modes: [ModelOption] = [[], .singleOwnership]

    @Test(arguments: modes) func aRootAnchoredAgainHasLiveChildren(options: ModelOption) {
        let model = StRoot(child: StChild(value: 1), items: [StItem(id: 1), StItem(id: 2)])
        for _ in 1...3 {
            let (live, anchor) = model.returningAnchor(options: options)
            #expect(live.child.value == 1 && live.items.map(\.value) == [0, 0])
            live.child.value += 1
            live.items[0].value = 5
            live.items.removeLast()
            #expect(live.child.value == 2 && live.child.context?.parents.first === live.context)
            #expect(live.items.map(\.value) == [5] && live.items[0].context?.parents.first === live.context)
            withExtendedLifetime(anchor) {}
        }
    }

    @Test(arguments: modes) func aDefaultDependencyHasLiveChildrenInEachTree(options: ModelOption) {
        for _ in 1...3 {
            let (reader, anchor) = StReader().returningAnchor(options: options)
            #expect(reader.store.child.value == 1 && reader.store.items.map(\.value) == [0])
            reader.store.child.value += 1
            reader.store.items[0].value = 5
            #expect(reader.store.child.value == 2 && reader.store.items.map(\.value) == [5])
            #expect(reader.store.child.context?.parents.first === reader.store.context)
            withExtendedLifetime(anchor) {}
        }
    }

    @Test(arguments: modes) func anInjectedDependencyHasLiveChildrenInEachTree(options: ModelOption) {
        let store = StStore()
        for _ in 1...3 {
            let (reader, anchor) = StReader().returningAnchor(options: options) { $0[StStore.self] = store }
            #expect(reader.store.child.value == 1)
            reader.store.child.value += 1
            #expect(reader.store.child.value == 2)
            #expect(reader.store.child.context?.parents.first === reader.store.context)
            withExtendedLifetime(anchor) {}
        }
    }

    @Test(arguments: modes) func treesUsingOneModelAtOnceEachGetTheirOwn(options: ModelOption) async {
        for _ in 0..<20 {
            let store = StStore()
            await withTaskGroup(of: Void.self) { group in
                for index in 0..<8 {
                    group.addTask {
                        let (reader, anchor) = StReader().returningAnchor(options: options) { $0[StStore.self] = store }
                        #expect(reader.store.child.value == 1 && reader.store.items.map(\.value) == [0])
                        reader.store.child.value = index
                        reader.store.items[0].value = index
                        await Task.yield()
                        #expect(reader.store.child.value == index && reader.store.items.map(\.value) == [index])
                        #expect(reader.store.child.context?.parents.first === reader.store.context)
                        withExtendedLifetime(anchor) {}
                    }
                }
            }
        }
    }

    @Test(arguments: modes, [false, true]) func aChildKeepsItsOverridesInEachTree(options: ModelOption, atOnce: Bool) {
        let store = StStore()
        store.value = 3
        let overriding = StParent(
            first: StReader(),
            second: StReader().withDependencies { $0[StStore.self] = store }
        )
        let configured = StConfigured(parent: overriding)
        var anchors: [Any] = []
        for _ in 1...3 {
            let (reader, anchor) = StOuter().returningAnchor(options: options) { $0[StConfigured.self] = configured }
            #expect(reader.configured.parent.first.store.value == 0)
            #expect(reader.configured.parent.second.store.value == 3)
            if atOnce { anchors.append(anchor) }
            withExtendedLifetime(anchor) {}
        }
        withExtendedLifetime(anchors) {}
    }

    @Test(arguments: modes, [false, true]) func twoInjectorsShareTheModel(options: ModelOption, inUseElsewhere: Bool) {
        let store = StStore()
        let other = inUseElsewhere ? StReader().withAnchor(options: options) { $0[StStore.self] = store } : nil
        let parent = StParent(
            first: StReader().withDependencies { $0[StStore.self] = store },
            second: StReader().withDependencies { $0[StStore.self] = store }
        ).withAnchor(options: options)
        parent.first.store.child.value = 7
        #expect(parent.second.store.child.value == 7)
        #expect(parent.first.store.context === parent.second.store.context)
        if let other { #expect(other.store.child.value == 1) }
    }
}

@Model private struct StRoot {
    var child: StChild
    var items: [StItem] = []
}

@Model private struct StChild {
    var value: Int
}

@Model private struct StItem {
    let id: Int
    var value = 0
}

@Model private struct StParent {
    var first: StReader
    var second: StReader
}

@Model private struct StReader {
    @ModelDependency var store: StStore
}

@Model private struct StOuter {
    @ModelDependency var configured: StConfigured
}

@Model private struct StConfigured {
    var parent = StParent(first: StReader(), second: StReader())
}

extension StConfigured: DependencyKey {
    static let liveValue = StConfigured()
    static let testValue = StConfigured()
}

@Model private struct StStore {
    var value = 0
    var child = StChild(value: 1)
    var items = [StItem(id: 1)]
}

extension StStore: DependencyKey {
    static let liveValue = StStore()
    static let testValue = StStore()
}
