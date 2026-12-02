import Testing
@testable import SwiftModel
import Dependencies

// `ModelOption.singleOwnership`, through the public `withAnchor(options:)`: what single
// ownership does not allow is reported, and a second owning place only points at the model.
// Each test uses its own model types, so the messages it matches are its own.

private func singleOwner<M: Model>(_ model: M) -> M {
    model.withAnchor(options: .singleOwnership)
}

private func issueText(_ issue: Issue) -> String {
    issue.comments.map(\.rawValue).joined()
}

@Model private struct SOItem { let id: Int }
@Model private struct SOLists {
    var left: [SOItem] = []
    var right: [SOItem] = []
}

@Model private struct SORepeatItem { let id: Int }
@Model private struct SORepeatLists {
    var left: [SORepeatItem] = []
    var right: [SORepeatItem] = []
}

@Model private struct SOStillAliveItem { let id: Int }
@Model private struct SOStillAliveLists {
    var left: [SOStillAliveItem] = []
    var right: [SOStillAliveItem] = []
}

@Model private struct SOKeepItem { let id: Int }
@Model private struct SOKeepItemLists {
    var left: [SOKeepItem] = []
    var right: [SOKeepItem] = []
}

@Model private struct SOMovedItem { let id: Int }
@Model private struct SOMovedLists {
    var left: [SOMovedItem] = []
    var right: [SOMovedItem] = []
}

@Model private struct SOGraftItem { let id: Int }
@Model private struct SOGraftList { var items: [SOGraftItem] = [] }

@Model private struct SOMoveItem { let id: Int }
@Model private struct SOMoveLists {
    var left: [SOMoveItem] = []
    var right: [SOMoveItem] = []
}

@Model private struct SOStepItem { let id: Int }
@Model private struct SOStepLists {
    var left: [SOStepItem] = []
    var right: [SOStepItem] = []
    var other: [SOStepItem] = []
}

@Model private struct SOTwoTargetsItem { let id: Int }
@Model private struct SOTwoTargetsLists {
    var left: [SOTwoTargetsItem] = []
    var right: [SOTwoTargetsItem] = []
    var other: [SOTwoTargetsItem] = []
}

@Model private struct SORemoveFirstItem { let id: Int }
@Model private struct SORemoveFirstLists {
    var left: [SORemoveFirstItem] = []
    var right: [SORemoveFirstItem] = []
}

@Model private struct SORefItem { let id: Int }
@Model private struct SORefHolder {
    var items: [SORefItem] = []
    @ModelRef var selected: SORefItem?
}

@Model private struct SOCrossItem { let id: Int }
@Model private struct SOCrossList { var items: [SOCrossItem] = [] }

@Model private struct SOPlainItem { let id: Int }
@Model private struct SOPlainLists {
    var left: [SOPlainItem] = []
    var right: [SOPlainItem] = []
}

@Model private struct SOService { var count = 0 }
extension SOService: DependencyKey {
    static let liveValue = SOService()
    static let testValue = SOService()
}
@Model private struct SOServiceUser {
    let id: String
    @ModelDependency var service: SOService
}
@Model private struct SOServiceRoot {
    var service = SOService()
    var users: [SOServiceUser] = []
}

struct SingleOwnershipTests {
    @Test func modelInTwoPropertiesIsReported() {
        let lists = singleOwner(SOLists(left: [SOItem(id: 1)]))
        withKnownIssue {
            lists.right.append(lists.left[0])
        } matching: { issue in
            let text = issueText(issue)
            return text.contains("SOItem is held by SOLists.left and SOLists.right")
                && text.contains("SOLists.left owns it, so SOLists.right should point at it with @ModelRef")
        }
    }

    @Test func aViolationIsReportedOncePerHierarchy() {
        let lists = singleOwner(SORepeatLists(left: [SORepeatItem(id: 1)]))
        let count = LockIsolated(0)
        withKnownIssue {
            lists.right.append(lists.left[0])
            lists.right.removeAll()
            lists.right.append(lists.left[0])
        } matching: { issue in
            count.withValue { $0 += 1 }
            return issueText(issue).contains("SORepeatItem is held by")
        }
        #expect(count.value == 1)
    }

    @Test func aSecondOwnerIsOnlyAReference() {
        // The first owner keeps the model alive and decides where it sits. The second
        // property still holds the same live model, but removing it from its owner
        // removes it, and the second property then holds the removed model.
        let lists = singleOwner(SOStillAliveLists(left: [SOStillAliveItem(id: 1)]))
        let item = lists.left[0]
        withKnownIssue {
            lists.right.append(item)
        }
        #expect(item.node.isAlive)
        #expect(lists.right[0].node.isAlive)
        #expect(item.node.mapHierarchy(for: .parent) { $0 is SOStillAliveLists ? "lists" : nil } == ["lists"])

        lists.left.removeAll()
        #expect(!item.node.isAlive)
        #expect(lists.right.map(\.id) == [1])
        #expect(!lists.right[0].node.isAlive)

        // The list holding the removed model can still be written.
        lists.right.append(SOStillAliveItem(id: 2))
        #expect(lists.right.map(\.id) == [1, 2])
        #expect(lists.right[1].node.isAlive)
        lists.right.removeAll()
        #expect(lists.right.isEmpty)
    }

    @Test func removingTheReferenceLeavesTheOwner() {
        let lists = singleOwner(SOKeepItemLists(left: [SOKeepItem(id: 1)]))
        let item = lists.left[0]
        withKnownIssue {
            lists.right.append(item)
        }
        lists.right.removeAll()
        #expect(item.node.isAlive)
        lists.right.append(item)  // reported once per hierarchy, demoted again
        lists.right.removeAll()
        #expect(item.node.isAlive)
        lists.left.removeAll()
        #expect(!item.node.isAlive)
    }

    @Test func aMoveInsideATransactionMovesTheOwner() {
        let lists = singleOwner(SOMovedLists(left: [SOMovedItem(id: 1)]))
        let item = lists.left[0]
        lists.node.transaction {
            lists.right.append(item)
            lists.left.removeAll()
        }
        #expect(item.node.isAlive)
        lists.right.removeAll()
        #expect(!item.node.isAlive)
    }

    @Test func aMoveNeverSharesTheModel() {
        // At no point does the model have two parents: the new place points at it until
        // the old place lets go, then takes it over.
        let lists = singleOwner(SOStepLists(left: [SOStepItem(id: 1)]))
        let item = lists.left[0]
        lists.node.transaction {
            lists.right.append(item)
            #expect(item.context?.parents.count == 1)
            lists.left.removeAll()
            #expect(item.node.isAlive)
            #expect(item.context?.parents.count == 1)
            #expect(item.node.mapHierarchy(for: .parent) { $0 is SOStepLists ? "lists" : nil } == ["lists"])
        }
        #expect(item.context?.parents.count == 1)
        // The new place owns it now: removing it there removes it.
        lists.right.removeAll()
        #expect(!item.node.isAlive)
    }

    @Test func aMoveGoesToTheFirstNewPlaceAndTheOtherIsReported() {
        let lists = singleOwner(SOTwoTargetsLists(left: [SOTwoTargetsItem(id: 1)]))
        let item = lists.left[0]
        withKnownIssue {
            lists.node.transaction {
                lists.right.append(item)
                lists.other.append(item)
                lists.left.removeAll()
            }
        } matching: { issue in
            issueText(issue).contains("SOTwoTargetsItem is held by SOTwoTargetsLists.right and SOTwoTargetsLists.other")
        }
        lists.other.removeAll()
        #expect(item.node.isAlive)
        lists.right.removeAll()
        #expect(!item.node.isAlive)
    }

    @Test func removingBeforeAddingInATransactionMovesTheModel() {
        let lists = singleOwner(SORemoveFirstLists(left: [SORemoveFirstItem(id: 1)]))
        let item = lists.left[0]
        lists.node.transaction {
            lists.left.removeAll()
            lists.right.append(item)
            #expect(item.node.isAlive)
        }
        #expect(item.node.isAlive)
        #expect(lists.right.map(\.id) == [1])
        #expect(item.context?.parents.count == 1)
        lists.right.removeAll()
        #expect(!item.node.isAlive)
    }

    @Test func removingInATransactionWithoutAddingRemovesTheModelWhenItEnds() {
        let lists = singleOwner(SORemoveFirstLists(left: [SORemoveFirstItem(id: 1)]))
        let item = lists.left[0]
        lists.node.transaction {
            lists.left.removeAll()
        }
        #expect(!item.node.isAlive)
    }

    @Test func aModelFromAnotherHierarchyIsOnlyAReference() {
        let list = singleOwner(SOGraftList())
        let other = SOGraftItem(id: 1).withAnchor()
        withKnownIssue {
            list.items.append(other)
        }
        #expect(other.node.mapHierarchy(for: .parent) { _ in 1 }.isEmpty)
        list.items.removeAll()
        #expect(other.node.isAlive)
    }

    @Test func moveInsideATransactionIsNotReported() {
        let lists = singleOwner(SOMoveLists(left: [SOMoveItem(id: 1)]))
        let item = lists.left[0]
        lists.node.transaction {
            lists.right.append(item)
            lists.left.removeAll()
        }
        #expect(lists.right.map(\.id) == [1])
    }

    @Test func modelRefIsNotReported() {
        let holder = singleOwner(SORefHolder(items: [SORefItem(id: 1)]))
        holder.selected = holder.items[0]
        #expect(holder.$selected.isAlive)
    }

    @Test func modelFromAnotherHierarchyIsReported() {
        let list = singleOwner(SOCrossList())
        let other = SOCrossItem(id: 1).withAnchor()
        withKnownIssue {
            list.items.append(other)
        } matching: { issue in
            let text = issueText(issue)
            return text.contains("SOCrossItem, anchored in another hierarchy (SOCrossItem), is stored in SOCrossList.items")
                && text.contains("can't be owned across anchored hierarchies")
        }
    }

    @Test func withoutTheOptionNothingIsReported() {
        let lists = SOPlainLists(left: [SOPlainItem(id: 1)]).withAnchor()
        lists.right.append(lists.left[0])
        #expect(lists.right.map(\.id) == [1])
    }

    @Test func sharedDependencyModelsAreNotReported() {
        // Injecting one instance at several places, or injecting a child the tree already
        // owns, are allowed under single ownership.
        let root = singleOwner(SOServiceRoot())
        let shared = SOService()
        root.users.append(SOServiceUser(id: "a").withDependencies { $0[SOService.self] = shared })
        root.users.append(SOServiceUser(id: "b").withDependencies { $0[SOService.self] = shared })
        root.users.append(SOServiceUser(id: "c").withDependencies { $0[SOService.self] = root.service })
        root.users[0].service.count += 1
        #expect(root.users[1].service.count == 1)
    }

    @Test func returningAnchorTakesOptions() {
        let (lists, anchor) = SOLists(left: [SOItem(id: 2)]).returningAnchor(options: .singleOwnership)
        withKnownIssue {
            lists.right.append(lists.left[0])
        } matching: { issue in
            issueText(issue).contains("SOItem is held by SOLists.left and SOLists.right")
        }
        withExtendedLifetime(anchor) {}
    }
}

@Model private struct SOTraitItem { let id: Int }
@Model private struct SOTraitLists {
    var left: [SOTraitItem] = []
    var right: [SOTraitItem] = []
}

@Suite(.modelTesting(exhaustivity: .off))
struct SingleOwnershipModelTestingTests {
    @Test func optionsReachTheTestScope() {
        let lists = SOTraitLists(left: [SOTraitItem(id: 1)]).withAnchor(options: .singleOwnership)
        withKnownIssue {
            lists.right.append(lists.left[0])
        } matching: { issue in
            issue.comments.map(\.rawValue).joined().contains("SOTraitItem is held by SOTraitLists.left and SOTraitLists.right")
        }
    }
}
