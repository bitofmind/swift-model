@testable import SwiftModel
import SwiftModel
import Testing
import ConcurrencyExtras
import Observation

/// A model stored in a second property keeps its owner: its lifecycle and events are those of a
/// model held once. `SingleOwnershipTests` covers what is reported.
struct SharedModelTests {
    @Test func testBasicSharing() async {
        let testResult = TestResult()
        await waitUntilRemoved {
            let parent = Parent().withAnchor {
                $0.testResult = testResult
            }

            withKnownIssue { parent.children.append(parent.child) }

            return parent
        }

        #expect(testResult.value == "PC0pc0")
    }

    @Test func testReassign() async {
        let testResult = TestResult()
        await waitUntilRemoved {
            let parent = Parent().withAnchor {
                $0.testResult = testResult
            }

            let child = Child(id: 2)
            parent.children.append(child)
            #expect(testResult.value == "PC0C2")
            withKnownIssue { parent.child = parent.children[0] }
            #expect(testResult.value == "PC0C2c0")

            return parent
        }

        #expect(testResult.value == "PC0C2c0pc2")
    }

    @Test func testArray() async {
        let testResult = TestResult()
        await waitUntilRemoved {
            let parent = Parent().withAnchor {
                $0.testResult = testResult
            }

            let child = Child(id: 2)
            parent.children.append(child)
            parent.children.append(child)

            return parent
        }

        #expect(testResult.value == "PC0C2pc0c2")
    }

    @Test func testArrayAlt() async {
        let testResult = TestResult()
        await waitUntilRemoved {
            let parent = Parent().withAnchor {
                $0.testResult = testResult
            }

            withKnownIssue { parent.children.append(parent.child) }
            parent.child = Child(id: 2)
            // Its owner let go of it: child 0 is removed, though `children` still points at it.
            #expect(testResult.value == "PC0c0C2")

            parent.children.removeAll()
            #expect(testResult.value == "PC0c0C2")

            return parent
        }

        #expect(testResult.value == "PC0c0C2pc2")
    }

    @Test func testMultipleInit() async {
        let testResult = TestResult()
        await waitUntilRemoved {
            let leaf = Leaf()
            withKnownIssue {
                let _ = Parent(child: Child(id: 1, leaf: leaf), children: [Child(id: 2, leaf: leaf)]).withAnchor {
                    $0.testResult = testResult
                }
            }

            return leaf
        }

        // The first child that holds the leaf owns it, so the leaf goes with that child.
        #expect(testResult.value == "PC1LC2pc1lc2")
    }

    @Test(.modelTesting) func testEvents() async throws {
        let testResult = TestResult()

        let parent = EventParent().withAnchor {
            $0.testResult = testResult
        }

        withKnownIssue { parent.children.append(parent.child) }
        parent.sendEvent("p")
        parent.child.sendEvent("c")

        await expect {
            parent.children.count == 1
            parent.didSend("p")
            parent.child.didSend("c")
        }
        try await waitUntil(testResult.value == "CpPc" || testResult.value == "PcCp")
    }
}

@Model
private struct Parent {
    var child: Child = Child(id: 0)
    var children: [Child] = []

    func onActivate() {
        node.testResult.add("P")
        node.onCancel {
            node.testResult.add("p")
        }
    }
}

@Model
private struct Child: Equatable {
    var id: Int
    var leaf: Leaf? = nil

    func onActivate() {
        node.testResult.add("C\(id)")
        node.onCancel {
            node.testResult.add("c\(id)")
        }

    }
}

@Model
private struct Leaf: Equatable {
    func onActivate() {
        node.testResult.add("L")
        node.onCancel {
            node.testResult.add("l")
        }
    }
}

@Model
private struct EventParent {
    var child: EventChild = EventChild(id: 0)
    var children: [EventChild] = []

    func sendEvent(_ event: String) {
        node.send(event, to: .descendants)
    }

    func onActivate() {
        node.forEach(node.events(ofType: String.self)) {
            node.testResult.add("P" + $0)
        }
    }
}

@Model
private struct EventChild: Equatable {
    var id: Int

    func sendEvent(_ event: String) {
        node.send(event, to: .ancestors)
    }

    func onActivate() {
        node.forEach(node.events(ofType: String.self)) {
            node.testResult.add("C" + $0)
        }
    }
}
