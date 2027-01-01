import ConcurrencyExtras
import Testing
@testable import SwiftModel

private extension EnvironmentKeys {
    var parentChangeFlag: EnvironmentStorage<Bool> { .init(defaultValue: false) }
}

@Model private struct Leaf {
    var value = 0
}

@Model private struct Branch {
    var leaf: Leaf? = nil
}

@Model private struct Root {
    var first = Branch(leaf: Leaf())
    var second = Branch()
}

/// A model that is moved or removed changes parents, which updates the observers that read its
/// environment or its parents. Inside a `node.transaction` they must wait for its end, like
/// the observers of properties: the transaction holds the tree's lock, and an observer that
/// doesn't merge changes takes its own lock to evaluate. Another thread that evaluates the same
/// observer holds that lock and waits for the tree's, so the two would wait for each other.
@Suite(.modelTesting(exhaustivity: .off))
struct ParentChangeInTransactionTests {
    @Test func aMoveUpdatesObserversAfterTheTransaction() async {
        let root = Root().withAnchor()
        let leaf = root.first.leaf!
        let evaluations = LockIsolated(0)
        let observed = Observed(coalesceUpdates: false) {
            evaluations.withValue { $0 += 1 }
            return leaf.node.environment.parentChangeFlag
        }
        let before = evaluations.value

        root.node.transaction {
            root.second.leaf = leaf
            root.first.leaf = nil
            #expect(evaluations.value == before, "evaluated while the transaction holds the tree's lock")
        }

        #expect(evaluations.value > before)
        withExtendedLifetime(observed) {}
    }

    /// A new child has had no other parent, so adding it is only a change of the property, in a
    /// transaction as outside one.
    @Test(arguments: [false, true])
    func aNewChildIsNotReportedAsAParentChange(inTransaction: Bool) async {
        let root = Root().withAnchor()
        let kinds = LockIsolated<[ModificationKind]>([])
        let cancel = root.node._context!.onAnyModification { source in
            { kinds.withValue { $0.append(source.kind) } }
        }

        if inTransaction {
            root.node.transaction { root.second.leaf = Leaf() }
        } else {
            root.second.leaf = Leaf()
        }

        #expect(kinds.value == [.properties])
        cancel()
    }

    @Test func aRemovalUpdatesObserversAfterTheTransaction() async {
        let root = Root().withAnchor()
        let leaf = root.first.leaf!
        let evaluations = LockIsolated(0)
        let observed = Observed(coalesceUpdates: false) {
            evaluations.withValue { $0 += 1 }
            return leaf.node.environment.parentChangeFlag
        }
        let before = evaluations.value

        root.node.transaction {
            root.first.leaf = nil
            #expect(evaluations.value == before, "evaluated while the transaction holds the tree's lock")
        }
        withExtendedLifetime(observed) {}
    }
}
