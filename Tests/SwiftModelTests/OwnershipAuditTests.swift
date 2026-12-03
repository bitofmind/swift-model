import Testing
@testable import SwiftModel
import Dependencies

// Findings are recorded process-wide, so each test uses its own model types and
// filters by type name.
private func findings(for model: String) -> [OwnershipAudit.Finding] {
    OwnershipAudit.recordedFindings.filter { $0.model == model }
}

private func audited<M: Model>(_ model: M) -> M {
    withModelOptions([.auditOwnership]) { model.withAnchor() }
}

// MARK: - Models held in two properties

@Model private struct SecondOwnerItem { let id: Int }
@Model private struct SecondOwnerLists {
    var left: [SecondOwnerItem] = []
    var right: [SecondOwnerItem] = []
}

@Model private struct MoveItem { let id: Int }
@Model private struct MoveLists {
    var left: [MoveItem] = []
    var right: [MoveItem] = []
}

@Model private struct SequentialMoveItem { let id: Int }
@Model private struct SequentialMoveLists {
    var left: [SequentialMoveItem] = []
    var right: [SequentialMoveItem] = []
}

@Model private struct FreshItem { let id: Int }
@Model private struct FreshList { var items: [FreshItem] = [] }

@Model private struct OptionalChild { var value = 0 }
@Model private struct OptionalHolders {
    var owner: OptionalChild? = OptionalChild()
    var other: OptionalChild?
}

// MARK: - Cross tree

@Model private struct CrossTreeItem { let id: Int }
@Model private struct CrossTreeList { var items: [CrossTreeItem] = [] }

// MARK: - Dependencies

private struct AuditFlavor: DependencyKey, Sendable {
    var name: String
    static let liveValue = AuditFlavor(name: "default")
    static let testValue = AuditFlavor(name: "default")
}

@Model private struct FirstReaderService { var count = 0 }
extension FirstReaderService: DependencyKey {
    static let liveValue = FirstReaderService()
    static let testValue = FirstReaderService()
}
@Model private struct FirstReaderUser {
    let id: String
    @ModelDependency var service: FirstReaderService
}
@Model private struct FirstReaderRoot { var users: [FirstReaderUser] = [] }

@Model private struct NestedReaderService { var count = 0 }
extension NestedReaderService: DependencyKey {
    static let liveValue = NestedReaderService()
    static let testValue = NestedReaderService()
}
@Model private struct NestedReaderUser {
    let id: String
    @ModelDependency var service: NestedReaderService
}
@Model private struct NestedReaderGroup { var users: [NestedReaderUser] = [] }
@Model private struct NestedReaderRoot { var groups: [NestedReaderGroup] = [] }

@Model private struct PlainReaderService { var count = 0 }
extension PlainReaderService: DependencyKey {
    static let liveValue = PlainReaderService()
    static let testValue = PlainReaderService()
}
@Model private struct PlainReaderUser {
    let id: String
    @ModelDependency var service: PlainReaderService
}
@Model private struct PlainReaderRoot { var users: [PlainReaderUser] = [] }

@Model private struct InjectedService { var count = 0 }
extension InjectedService: DependencyKey {
    static let liveValue = InjectedService()
    static let testValue = InjectedService()
}
@Model private struct InjectedUser {
    let id: String
    @ModelDependency var service: InjectedService
}
@Model private struct InjectedRoot { var users: [InjectedUser] = [] }

@Model private struct ChildService { var count = 0 }
extension ChildService: DependencyKey {
    static let liveValue = ChildService()
    static let testValue = ChildService()
}
@Model private struct ChildServiceUser {
    let id: String
    @ModelDependency var service: ChildService
}
@Model private struct ChildServiceRoot {
    var service = ChildService()
    var users: [ChildServiceUser] = []
}

@Model private struct StoredDepService { var count = 0 }
extension StoredDepService: DependencyKey {
    static let liveValue = StoredDepService()
    static let testValue = StoredDepService()
}
@Model private struct StoredDepUser {
    let id: String
    @ModelDependency var service: StoredDepService
}
@Model private struct StoredDepRoot {
    var users: [StoredDepUser] = []
    var held: StoredDepService? = nil
}

struct OwnershipAuditTests {
    @Test func modelInTwoPropertiesIsReported() {
        let lists = audited(SecondOwnerLists(left: [SecondOwnerItem(id: 1)]))
        lists.right.append(lists.left[0])

        let found = findings(for: "SecondOwnerItem")
        #expect(found.map(\.kind) == [.secondOwner])
        #expect(found.first?.places == ["SecondOwnerLists.left", "SecondOwnerLists.right"])
    }

    @Test func moveInsideATransactionIsNotReported() {
        let lists = audited(MoveLists(left: [MoveItem(id: 1)]))
        let item = lists.left[0]
        lists.node.transaction {
            lists.right.append(item)
            lists.left.removeAll()
        }

        #expect(findings(for: "MoveItem").isEmpty)
        #expect(lists.right.count == 1)
    }

    @Test func addThenRemoveOutsideATransactionIsReported() {
        // Two separate writes: in between, the item has two owners.
        let lists = audited(SequentialMoveLists(left: [SequentialMoveItem(id: 1)]))
        let item = lists.left[0]
        lists.right.append(item)
        lists.left.removeAll()

        #expect(findings(for: "SequentialMoveItem").map(\.kind) == [.secondOwner])
    }

    @Test func freshModelsAreNotReported() {
        let list = audited(FreshList())
        list.items.append(FreshItem(id: 1))
        list.items.append(FreshItem(id: 2))
        list.items.removeFirst()

        #expect(findings(for: "FreshItem").isEmpty)
    }

    @Test func optionalChildInTwoPropertiesIsReported() {
        let holders = audited(OptionalHolders())
        holders.other = holders.owner

        #expect(findings(for: "OptionalChild").first?.places == ["OptionalHolders.owner", "OptionalHolders.other"])
    }

    @Test func modelFromAnotherTreeIsReported() {
        let list = audited(CrossTreeList())
        let other = CrossTreeItem(id: 1).withAnchor()
        list.items.append(other)

        let found = findings(for: "CrossTreeItem")
        #expect(found.map(\.kind) == [.crossTree])
        #expect(found.first?.places == ["CrossTreeItem", "CrossTreeList.items"])
    }

    @Test func defaultDependencyFirstReadBelowAnOverrideIsReported() {
        let root = audited(FirstReaderRoot())
        root.users.append(FirstReaderUser(id: "a").withDependencies { $0[AuditFlavor.self] = AuditFlavor(name: "A") })
        _ = root.users[0].service.count
        root.users.append(FirstReaderUser(id: "b"))
        _ = root.users[1].service.count

        let found = findings(for: "FirstReaderService")
        #expect(found.map(\.kind) == [.dependencyFirstReader])
        // The reader has the override itself: named once, then the root.
        #expect(found.first?.places == ["FirstReaderUser", "FirstReaderRoot"])
    }

    @Test func defaultDependencyFirstReadBelowAnAncestorsOverrideNamesBoth() {
        let root = audited(NestedReaderRoot())
        root.groups.append(
            NestedReaderGroup(users: [NestedReaderUser(id: "a")])
                .withDependencies { $0[AuditFlavor.self] = AuditFlavor(name: "group") }
        )
        _ = root.groups[0].users[0].service.count

        let found = findings(for: "NestedReaderService")
        #expect(found.map(\.kind) == [.dependencyFirstReader])
        #expect(found.first?.places == ["NestedReaderUser", "NestedReaderGroup", "NestedReaderRoot"])
        #expect(found.first?.message.contains("below a dependency override at NestedReaderGroup") == true)
    }

    @Test func dependencyModelWithManyReadersIsNotReported() {
        let root = audited(PlainReaderRoot())
        root.users.append(PlainReaderUser(id: "a"))
        root.users.append(PlainReaderUser(id: "b"))
        _ = root.users[0].service.count
        _ = root.users[1].service.count

        #expect(findings(for: "PlainReaderService").isEmpty)
    }

    @Test func sameInstanceInjectedTwiceIsReported() {
        let service = InjectedService()
        let root = audited(InjectedRoot())
        root.users.append(InjectedUser(id: "a").withDependencies { $0[InjectedService.self] = service })
        root.users.append(InjectedUser(id: "b").withDependencies { $0[InjectedService.self] = service })

        #expect(findings(for: "InjectedService").map(\.kind) == [.dependencyInjectedTwice])
    }

    @Test func childInjectedAsDependencyIsReported() {
        let root = audited(ChildServiceRoot())
        root.users.append(ChildServiceUser(id: "a").withDependencies { $0[ChildService.self] = root.service })

        let found = findings(for: "ChildService")
        #expect(found.map(\.kind) == [.childInjectedAsDependency])
        #expect(found.first?.places == ["ChildServiceRoot.service", "ChildServiceUser"])
    }

    @Test func dependencyStoredInPropertyIsReported() {
        let root = audited(StoredDepRoot())
        root.users.append(StoredDepUser(id: "a").withDependencies { $0[StoredDepService.self] = StoredDepService() })
        root.held = root.users[0].service

        let found = findings(for: "StoredDepService")
        #expect(found.map(\.kind) == [.dependencyStoredInProperty])
        #expect(found.first?.places == ["StoredDepRoot.held", "StoredDepUser"])
    }
}
