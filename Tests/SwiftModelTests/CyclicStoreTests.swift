import Testing
import IssueReporting
import Dependencies
@testable import SwiftModel

// A model stored inside itself, directly or through other models, has no end: every walk over
// the model's values would overflow the stack. Such a write is reported and changes nothing.
@Suite(.modelTesting(exhaustivity: .off))
struct CyclicStoreTests {
    @Test(arguments: [ModelOption(), .singleOwnership]) func anAncestorStoredInItsDescendant(options: ModelOption) {
        let root = CyNode(id: 0, next: CyNode(id: 1, next: CyNode(id: 2))).withAnchor(options: options)
        let middle = root.next!
        let leaf = middle.next!

        for ancestor in [root, middle, leaf] {
            #expect(refuses { leaf.next = ancestor })
            #expect(refuses { leaf.items = [CyNode(id: 3), ancestor] })
            #expect(refuses { leaf.slots = [.node(ancestor)] })
            #expect(refuses { leaf.existential = ancestor })
            #expect(refuses { leaf.existentials = [ancestor] })
            // Inside a new model, at any depth.
            #expect(refuses { leaf.next = CyNode(id: 4, next: CyNode(id: 5, items: [ancestor])) })
            #expect(refuses { leaf.items = [CyNode(id: 6, next: ancestor)] })
        }
        #expect(leaf.next == nil && leaf.items.isEmpty && leaf.slots.isEmpty)
        #expect(leaf.existential == nil && leaf.existentials.isEmpty)

        // Nothing is left behind, and the models still work.
        #expect(root.context!.parents.isEmpty)
        leaf.items = [CyNode(id: 7)]
        #expect(leaf.items.map(\.id) == [7])
        root.next = nil
        #expect(root.node.isAlive && !leaf.node.isAlive)
    }

    @Test(arguments: [ModelOption(), .singleOwnership]) func anAncestorStoredInASingleModelProperty(options: ModelOption) {
        let root = CySingleRoot(child: CySingleHolder(target: CyNode(id: 1))).withAnchor(options: options)
        let node = root.child.target
        node.next = CyNode(id: 2, single: CySingleHolder(target: CyNode(id: 3)))
        let holder = node.next!.single!
        #expect(refuses { holder.target = node })
        #expect(refuses { holder.target = CyNode(id: 4, next: node) })
        #expect(holder.target.id == 3)
    }

    /// Neither is an ancestor of the other, but the second store would close the loop.
    @Test(arguments: [ModelOption(), .singleOwnership]) func twoModelsStoredInEachOther(options: ModelOption) {
        let root = CyNode(id: 0, items: [CyNode(id: 1), CyNode(id: 2)]).withAnchor(options: options)
        let (a, b) = (root.items[0], root.items[1])
        withIssueReporters([]) { a.next = b }  // a second owner, with `.singleOwnership`
        #expect(refuses { b.next = a })
        #expect(b.next == nil)
        #expect(a.next?.id == 2)
    }

    /// The dependency model hangs below the root, which would be its own ancestor.
    @Test(arguments: [ModelOption(), .singleOwnership]) func theRootStoredInADependencyItReads(options: ModelOption) {
        let root = CyReader().withAnchor(options: options)
        let store = root.store
        #expect(refuses { store.reader = root })
        #expect(store.reader == nil)
        #expect(root.context!.parents.isEmpty)
        #expect(root.node.isAlive)
    }

    /// `@ModelRef` is the way to point back.
    @Test func aModelRefToAnAncestorIsAllowed() {
        let root = CyNode(id: 0, next: CyNode(id: 1)).withAnchor()
        root.next!.back = root
        #expect(root.next!.$back.isAlive)
    }

    private func refuses(_ write: () -> Void) -> Bool {
        let reporter = CapturingIssueReporter()
        withIssueReporters([reporter]) { write() }
        return reporter.messages.contains { $0.contains("would hold itself") }
    }
}

private protocol CyExisting: Model, Sendable {}

@ModelContainer
private enum CySlot: Identifiable, Sendable {
    case node(CyNode)
    var id: Int { switch self { case let .node(node): node.id } }
}

@Model
private struct CyNode: CyExisting {
    let id: Int
    var next: CyNode?
    var items: [CyNode] = []
    var slots: ContiguousArray<CySlot> = []
    var existential: (any CyExisting)?
    var existentials: [any CyExisting] = []
    var single: CySingleHolder?
    @ModelRef var back: CyNode?
}

@Model
private struct CySingleHolder {
    var target: CyNode
}

@Model
private struct CySingleRoot {
    var child: CySingleHolder
}

@Model
private struct CyReader {
    var value = 0
    @ModelDependency var store: CyStore
}

@Model
private struct CyStore {
    var reader: CyReader?
}

extension CyStore: DependencyKey {
    static let liveValue = CyStore()
    static let testValue = CyStore()
}
