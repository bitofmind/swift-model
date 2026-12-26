import Testing
import Dependencies
@testable import SwiftModel

// `$0.store.value = 5` in a `withDependencies` closure changes a dependency model in place,
// without setting `$0.store`. The model it reads is shared: the `static let` default every tree
// starts from, one live in another tree, or an ancestor's override. The change must reach the
// tree being configured, and only that one.
struct InPlaceDependencyOverrideTests {
    static let modes: [ModelOption] = [[], .singleOwnership]

    @Test(arguments: modes) func anOverrideStaysInItsTree(options: ModelOption) {
        // Each tree goes before the next one is made, then all at once.
        for value in [5, nil, 7, nil] {
            let (model, anchor) = tree(options, value)
            #expect(model.store.value == value ?? 0)
            #expect(model.store.child.value == (value ?? 0) * 10)
            withExtendedLifetime(anchor) {}
        }
        let trees = [5, nil, 7, nil].map { ($0, tree(options, $0)) }
        for (value, (model, anchor)) in trees {
            #expect(model.store.value == value ?? 0)
            #expect(model.store.child.value == (value ?? 0) * 10)
            withExtendedLifetime(anchor) {}
        }
    }

    private func tree(_ options: ModelOption, _ value: Int?) -> (IpReader, ModelAnchor<IpReader>) {
        IpReader().returningAnchor(options: options) {
            guard let value else { return }
            $0.ipStore.value = value
            $0.ipStore.child.value = value * 10
        }
    }

    @Test(arguments: modes) func aLiveModelOfAnotherTreeIsNotWrittenTo(options: ModelOption) {
        let (first, anchor) = IpReader().returningAnchor(options: options)
        #expect(first.store.value == 0)
        let (second, secondAnchor) = IpReader().returningAnchor(options: options) { $0[IpStore.self].value = 5 }
        #expect(first.store.value == 0)
        #expect(second.store.value == 5)
        withExtendedLifetime((anchor, secondAnchor)) {}
    }

    @Test(arguments: modes) func aChildsOverrideDoesNotReachItsParent(options: ModelOption) {
        let child = IpReader().withDependencies { $0.ipStore.value = 2 }
        let (parent, anchor) = IpParent(child: child).returningAnchor(options: options) { $0.ipStore.value = 1 }
        #expect(parent.store.value == 1)
        #expect(parent.child.store.value == 2)
        parent.store.value = 3
        #expect(parent.child.store.value == 2)
        withExtendedLifetime(anchor) {}
    }

    /// Also when an earlier tree used the default and is gone: each override is a model of its own.
    @Test(arguments: modes) func siblingsKeepTheirOwnOverrides(options: ModelOption) {
        for _ in 1...3 {
            let siblings = [1, 2, 3].map { value in
                IpReader().withDependencies {
                    $0.ipStore.value = value
                    $0.ipStore.child = IpPart(value: value * 10)
                }
            }
            let (parent, anchor) = IpSiblings(readers: siblings).returningAnchor(options: options)
            #expect(parent.readers.map(\.store.value) == [1, 2, 3])
            #expect(parent.readers.map(\.store.child.value) == [10, 20, 30])
            #expect(parent.store.value == 0)
            #expect(parent.store.child.value == 0)
            #expect(Set(parent.readers.map(\.store.modelID) + [parent.store.modelID]).count == 4)
            withExtendedLifetime(anchor) {}
        }
    }

    @Test(arguments: modes) func onlyReadingItInAChildOverridesNothing(options: ModelOption) {
        let child = IpReader().withDependencies { _ = $0.ipStore.value }
        let (parent, anchor) = IpParent(child: child).returningAnchor(options: options) { $0.ipStore.value = 1 }
        parent.store.value = 3
        #expect(parent.child.store.value == 3)
        withExtendedLifetime(anchor) {}
    }

    @Test(arguments: modes) func replacingAModelItHolds(options: ModelOption) {
        let (model, anchor) = IpReader().returningAnchor(options: options) { $0.ipStore.child = IpPart(value: 4) }
        #expect(model.store.child.value == 4)
        withExtendedLifetime(anchor) {}
        let child = IpReader().withDependencies { $0.ipStore.child = IpPart(value: 6) }
        let (parent, parentAnchor) = IpParent(child: child).returningAnchor(options: options)
        #expect(parent.child.store.child.value == 6)
        #expect(parent.store.child.value == 0)
        withExtendedLifetime(parentAnchor) {}
    }

    /// A model kept from the closure is the live one, in every tree.
    @Test(arguments: modes) func aModelKeptFromTheClosureIsLive(options: ModelOption) {
        for value in 1...2 {
            var kept: IpStore?
            let (model, anchor) = IpReader().returningAnchor(options: options) { kept = $0.ipStore }
            kept?.value = value
            #expect(model.store.value == value)
            withExtendedLifetime(anchor) {}
        }
    }

    @Test(arguments: modes) func settingItFirstKeepsTheInstance(options: ModelOption) {
        let store = IpStore()
        let (model, anchor) = IpReader().returningAnchor(options: options) {
            $0.ipStore = store
            $0.ipStore.value = 5
        }
        #expect(store.value == 5)
        store.value = 6
        #expect(model.store.value == 6)
        withExtendedLifetime(anchor) {}
    }
}

@Model private struct IpParent {
    var child: IpReader
    @ModelDependency(\.ipStore) var store: IpStore
}

@Model private struct IpSiblings {
    var readers: [IpReader]
    @ModelDependency(\.ipStore) var store: IpStore
}

@Model private struct IpReader {
    @ModelDependency(\.ipStore) var store: IpStore
}

@Model private struct IpStore {
    var value = 0
    var child = IpPart()
}

@Model private struct IpPart {
    var value = 0
}

extension IpStore: DependencyKey {
    static let liveValue = IpStore()
    static let testValue = IpStore()
}

extension DependencyValues {
    fileprivate var ipStore: IpStore {
        get { self[IpStore.self] }
        set { self[IpStore.self] = newValue }
    }
}
