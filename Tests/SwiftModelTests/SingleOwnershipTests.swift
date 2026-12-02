import Testing
@testable import SwiftModel
import Dependencies

// `ModelOption.singleOwnership` reports what single ownership does not allow, through the
// public `withAnchor(options:)`, and changes no behaviour yet. Each test uses its own model
// types, so the messages it matches are its own.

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

@Model private struct SOMoveItem { let id: Int }
@Model private struct SOMoveLists {
    var left: [SOMoveItem] = []
    var right: [SOMoveItem] = []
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

    @Test func behaviourIsUnchanged() {
        // The option only reports: the second owner still keeps the model alive.
        let lists = singleOwner(SOStillAliveLists(left: [SOStillAliveItem(id: 1)]))
        let item = lists.left[0]
        withKnownIssue {
            lists.right.append(item)
        }
        lists.left.removeAll()
        #expect(item.node.isAlive)
        #expect(lists.right.map(\.id) == [1])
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
