import Testing
import Dependencies
@testable import SwiftModel

// A dependency whose type is optional: "nothing cached yet" must not read as "it is nil".
struct OptionalDependencyTests {
    @Test func readsTheOverride() {
        let model = OdReader().withAnchor { $0.odNumber = 5 }
        #expect(model.node.odNumber == 5)
        #expect(model.node.odNumber == 5)
        #expect(model.number == 5)
    }

    @Test func readsTheDefault() {
        #expect(OdReader().withAnchor().node.odNumber == 1)
    }

    @Test func nilOverridesTheDefault() {
        let model = OdReader().withAnchor { $0.odNumber = nil }
        #expect(model.node.odNumber == nil)
        #expect(model.number == nil)
    }

    @Test func anOptionalModelIsLive() {
        let model = OdReader().withAnchor { $0.odStore = OdStore(value: 3) }
        #expect(model.node.odStore?.value == 3)
        model.node.odStore?.value = 4
        #expect(model.node.odStore?.value == 4)
        #expect(model.node.odStore?.node.isAlive == true)
    }
}

// Two anchored roots, where the second uses the live model the first one owns.
@Suite(.modelTesting(exhaustivity: .off))
struct ModelRefAcrossRootsTests {
    static let modes: [ModelOption] = [[], .singleOwnership]

    @Test(arguments: modes) func aPropertyReachesTheOtherRootsModel(options: ModelOption) async {
        let (session, anchor) = OdSession().returningAnchor(options: options)
        session.store.value = 1
        let show = OdShow(store: session.store).withAnchor(options: options)
        #expect(show.store?.value == 1)
        await expect(show.seen == 1)
        session.store.value = 2
        await expect(show.seen == 2)
        show.store?.value = 3
        #expect(session.store.value == 3)
        withExtendedLifetime(anchor) {}
    }

    @Test(arguments: modes) func aDependencyReachesTheOtherRootsModel(options: ModelOption) {
        let (session, anchor) = OdSession().returningAnchor(options: options)
        session.store.value = 1
        let show = OdReader().withAnchor(options: options) { $0.odStoreRef = ModelRef(session.store) }
        #expect(show.node.odStoreRef.wrappedValue.value == 1)
        session.store.value = 2
        #expect(show.node.odStoreRef.wrappedValue.value == 2)
        withExtendedLifetime(anchor) {}
    }

    @Test(arguments: modes) func itIsGoneWithItsOwnRoot(options: ModelOption) {
        var session: (OdSession, ModelAnchor<OdSession>)? = OdSession().returningAnchor(options: options)
        let show = OdShow(store: session!.0.store).withAnchor(options: options)
        #expect(show.$store.alive != nil)
        session = nil
        #expect(show.$store.alive == nil)
    }
}

@Model private struct OdReader {
    @ModelDependency(\.odNumber) var number: Int?
}

@Model private struct OdSession {
    @ModelDependency var store: OdStore
}

@Model private struct OdShow {
    @ModelRef var store: OdStore?
    var seen: Int?

    func onActivate() {
        node.forEach(Observed { store?.value }) { seen = $0 }
    }
}

@Model private struct OdStore {
    var value = 0
}

extension OdStore: DependencyKey {
    static let liveValue = OdStore()
    static let testValue = OdStore()
}

private enum OdNumberKey: DependencyKey {
    static let liveValue: Int? = 1
    static let testValue: Int? = 1
}

private enum OdStoreKey: DependencyKey {
    static let liveValue: OdStore? = nil
    static let testValue: OdStore? = nil
}

private enum OdStoreRefKey: DependencyKey {
    static let liveValue = ModelRef(OdStore())
    static let testValue = ModelRef(OdStore())
}

extension DependencyValues {
    fileprivate var odNumber: Int? {
        get { self[OdNumberKey.self] }
        set { self[OdNumberKey.self] = newValue }
    }

    fileprivate var odStore: OdStore? {
        get { self[OdStoreKey.self] }
        set { self[OdStoreKey.self] = newValue }
    }

    fileprivate var odStoreRef: ModelRef<OdStore> {
        get { self[OdStoreRefKey.self] }
        set { self[OdStoreRefKey.self] = newValue }
    }
}
