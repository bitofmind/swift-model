import Testing
import Observation
import ConcurrencyExtras
@testable import SwiftModel

// The Studio editor's shape: a hover/inspect holder points at models that live under the
// timeline. With @ModelRef the holder never becomes a parent, so removing an item from the
// timeline removes it, and it keeps resolving its timeline through its last parent.

private protocol RefEditable: Model {}

@Model private struct RefTimeline {
    var title = "timeline"
    var items: [RefItem] = [RefItem(id: 1), RefItem(id: 2), RefItem(id: 3)]
}

@Model private struct RefItem: RefEditable {
    let id: Int
    var value = 0

    var timelineTitle: String {
        node.mapHierarchy(for: .ancestors) { $0 as? RefTimeline }.first?.title ?? "stand-in"
    }

    func onActivate() {
        node.testResult.add("on\(id) ")
        node.onCancel { node.testResult.add("off\(id) ") }
    }
}

@Model private struct RefHover {
    @ModelRef var hovered: (any RefEditable)?
    @ModelRef var inspected: RefItem?
    @ModelRef var selection: [RefItem] = []
    var focus: RefFocus = .none
    var drag: RefDrag? = nil
}

@ModelContainer private enum RefFocus {
    case none
    case item(ModelRef<RefItem>)
}

/// A plain struct, not a model: `@ModelRef` expands to plain storage.
private struct RefDrag: Sendable {
    @ModelRef var source: (any RefEditable)?
}

@Model private struct RefEditor {
    var timeline = RefTimeline()
    var hover = RefHover()
}

@Suite(.modelTesting(exhaustivity: .off))
struct ModelRefTests {
    private func makeEditor(_ result: TestResult) -> RefEditor {
        RefEditor().withAnchor { $0.testResult = result }
    }

    @Test func existentialReferenceDoesNotKeepTheModelAlive() {
        let result = TestResult()
        let editor = makeEditor(result)
        let item = editor.timeline.items[0]

        editor.hover.hovered = item
        #expect(editor.hover.$hovered.isAlive)
        #expect((editor.hover.hovered as? RefItem)?.timelineTitle == "timeline")

        editor.timeline.items.removeFirst()

        #expect(result.value.contains("off1"), "removing it from its owner tears it down: \(result.value)")
        #expect(!editor.hover.$hovered.isAlive)
        #expect(editor.hover.$hovered.alive == nil)
        // The plain value still reads the last state, with the timeline as its ancestor.
        #expect((editor.hover.hovered as? RefItem)?.timelineTitle == "timeline")
        #expect((editor.hover.hovered as? RefItem)?.id == 1)
    }

    @Test func referenceIsNotAParent() {
        let editor = makeEditor(TestResult())
        let item = editor.timeline.items[0]
        editor.hover.inspected = item
        editor.hover.selection = [item, editor.timeline.items[1]]
        #expect(item.node.mapHierarchy(for: .parent) { $0 as? RefHover }.isEmpty)
        #expect(item.timelineTitle == "timeline")
    }

    @Test func storingARemovedModelIsAllowed() {
        let editor = makeEditor(TestResult())
        let item = editor.timeline.items[0]
        editor.timeline.items.removeFirst()
        editor.hover.inspected = item   // refused for an owning property; fine for a reference
        #expect(editor.hover.inspected?.id == 1)
        #expect(editor.hover.$inspected.alive == nil)
    }

    @Test func referenceToAModelNotYetAnchoredBecomesAliveWithItsOwner() {
        let editor = makeEditor(TestResult())
        let item = RefItem(id: 9)
        editor.hover.inspected = item
        #expect(!editor.hover.$inspected.isAlive, "nothing owns it yet")
        editor.timeline.items.append(item)
        #expect(editor.hover.$inspected.isAlive)
        #expect(editor.hover.inspected?.timelineTitle == "timeline")
        editor.hover.inspected?.value = 3
        #expect(editor.timeline.items.last?.value == 3)
    }

    @Test func referenceToAModelNeverAnchoredIsNotAlive() {
        let editor = makeEditor(TestResult())
        editor.hover.inspected = RefItem(id: 10)
        #expect(!editor.hover.$inspected.isAlive)
        #expect(editor.hover.$inspected.alive == nil)
        #expect(editor.hover.$inspected.ifAlive { _ in true } == nil)
    }

    @Test func writesGoToTheLiveModel() {
        let editor = makeEditor(TestResult())
        editor.hover.inspected = editor.timeline.items[1]
        editor.hover.inspected?.value = 42
        #expect(editor.timeline.items[1].value == 42)
    }

    @Test func collectionReferenceKeepsOnlyLiveElements() {
        let editor = makeEditor(TestResult())
        editor.hover.selection = Array(editor.timeline.items)
        editor.timeline.items.remove(at: 1)
        #expect(editor.hover.selection.map(\.id) == [1, 2, 3])
        #expect(editor.hover.$selection.alive.map(\.id) == [1, 3])
        #expect(!editor.hover.$selection.isAlive)
    }

    @Test func enumPayloadReference() {
        let result = TestResult()
        let editor = makeEditor(result)
        editor.hover.focus = .item(ModelRef(editor.timeline.items[2]))
        editor.timeline.items.removeLast()
        #expect(result.value.contains("off3"))
        guard case .item(let ref) = editor.hover.focus else { Issue.record("lost the focus"); return }
        #expect(ref.alive == nil)
        #expect(ref.wrappedValue.id == 3)
    }

    @Test func plainStructReference() {
        let result = TestResult()
        let editor = makeEditor(result)
        editor.hover.drag = RefDrag(source: editor.timeline.items[0])
        #expect(editor.hover.drag?.$source.isAlive == true)
        editor.timeline.items.removeFirst()
        #expect(result.value.contains("off1"))
        #expect(editor.hover.drag?.$source.isAlive == false)
    }

    @Test func ifLiveRunsOnlyWhileLive() {
        let editor = makeEditor(TestResult())
        editor.hover.inspected = editor.timeline.items[0]
        let ran = editor.hover.$inspected.ifAlive { item in
            item.value = 7
            return item.id
        }
        #expect(ran == 1)
        #expect(editor.timeline.items[0].value == 7)

        editor.timeline.items.removeFirst()
        let ranAfter = editor.hover.$inspected.ifAlive { item in item.id }
        #expect(ranAfter == nil)
    }

    @Test func referencesCompareByIdentity() {
        let editor = makeEditor(TestResult())
        let a = editor.timeline.items[0], b = editor.timeline.items[1]
        #expect(ModelRef(a) == ModelRef(editor.timeline.items[0]))
        #expect(ModelRef(a) != ModelRef(b))
        a.value = 99   // state does not matter
        #expect(ModelRef(a) == ModelRef(editor.timeline.items[0]))
        #expect(ModelRef(a).description.contains("RefItem"))
    }

    @Test func isLiveIsObservable() async {
        let editor = makeEditor(TestResult())
        editor.hover.inspected = editor.timeline.items[0]
        let seen = LockIsolated<[Bool]>([])
        editor.node.forEach(Observed { editor.hover.$inspected.isAlive }) { value in seen.withValue { $0.append(value) } }
        await expect(seen.value == [true])
        editor.timeline.items.removeFirst()
        await expect(seen.value.last == false)
    }

    @Test func nodeIsAliveFollowsAnchoringAndRemoval() {
        let item = RefItem(id: 7)
        #expect(!item.node.isAlive, "never anchored: false, and no report")
        let editor = makeEditor(TestResult())
        editor.timeline.items.append(item)
        #expect(item.node.isAlive)
        #expect(editor.node.isAlive)
        editor.timeline.items.removeLast()
        #expect(!item.node.isAlive)
        #expect(editor.node.isAlive)
    }

    @Test func nodeIsAliveIsObservable() async {
        let editor = makeEditor(TestResult())
        let item = editor.timeline.items[0]
        let seen = LockIsolated<[Bool]>([])
        editor.node.forEach(Observed { item.node.isAlive }) { value in seen.withValue { $0.append(value) } }
        await expect(seen.value == [true])
        editor.timeline.items.removeFirst()
        await expect(seen.value.last == false)
    }

    @Test func nodeIsAliveMatchesTheReference() {
        let editor = makeEditor(TestResult())
        let item = editor.timeline.items[1]
        editor.hover.inspected = item
        #expect(item.node.isAlive == editor.hover.$inspected.isAlive)
        editor.timeline.items.remove(at: 1)
        #expect(item.node.isAlive == editor.hover.$inspected.isAlive)
        #expect(!item.node.isAlive)
    }

    @Test func readsThroughTheReferenceAreObserved() async {
        let editor = makeEditor(TestResult())
        editor.hover.inspected = editor.timeline.items[0]
        let seen = LockIsolated<[Int]>([])
        editor.node.forEach(Observed { editor.hover.inspected?.value ?? -1 }) { value in seen.withValue { $0.append(value) } }
        await expect(seen.value == [0])
        editor.timeline.items[0].value = 5
        await expect(seen.value.last == 5)
    }
}

@Suite(.modelTesting)
struct ModelRefExhaustiveTests {
    @Test func assigningAReferenceIsTrackedLikeAnyProperty() async {
        let editor = RefEditor().withAnchor { $0.testResult = TestResult() }
        editor.hover.inspected = editor.timeline.items[0]
        await expect(editor.hover.inspected?.id == 1)
    }
}
