import Testing
import ConcurrencyExtras
@testable import SwiftModel
import SwiftModel

/// The UndoManager recipe in Undo.md sets `node.undoSystem.backend` from a view's
/// `.task`, which runs after the model is anchored and activated. Until 1.11 the backend
/// was read once on activation, so that recipe recorded nothing.
@Suite(.modelTesting(exhaustivity: .off))
struct UndoBackendAfterAnchorTests {
    @Test func backendSetAfterAnchoringRecordsAndWiresAvailability() async {
        let model = LateBackendModel().withAnchor()
        let stack = ModelUndoStack()
        model.node.undoSystem.backend = stack

        model.name = "Alice"
        await expect(model.name == "Alice")
        #expect(stack.canUndo)
        await expect(model.node.undoSystem.canUndo)

        model.node.undoSystem.undo()
        await expect(model.name == "" && !model.node.undoSystem.canUndo && model.node.undoSystem.canRedo)
    }

    @Test func changesBeforeABackendAreNotRecorded() async {
        let model = LateBackendModel().withAnchor()
        model.name = "Before"
        await expect(model.name == "Before")

        let stack = ModelUndoStack()
        model.node.undoSystem.backend = stack
        #expect(!stack.canUndo)

        model.name = "After"
        await expect(model.name == "After")
        stack.undo()
        await expect(model.name == "Before")
        #expect(!stack.canUndo)
    }

    @Test func replacingTheBackendSendsLaterChangesToTheNewOne() async {
        let first = ModelUndoStack()
        let model = LateBackendModel().withAnchor { $0.undoSystem.backend = first }

        model.name = "A"
        await expect(model.node.undoSystem.canUndo)

        let second = ModelUndoStack()
        model.node.undoSystem.backend = second
        await expect(!model.node.undoSystem.canUndo)

        model.name = "B"
        await expect(model.node.undoSystem.canUndo)
        #expect(second.canUndo)
        first.undo()  // A's entry is still on the first stack
        await expect(model.name == "")
    }

    @Test func clearingTheBackendStopsRecording() async {
        let stack = ModelUndoStack()
        let model = LateBackendModel().withAnchor { $0.undoSystem.backend = stack }
        model.name = "A"
        await expect(model.node.undoSystem.canUndo)

        model.node.undoSystem.backend = nil
        await expect(!model.node.undoSystem.canUndo)

        model.name = "B"
        await expect(model.name == "B")
        stack.undo()
        await expect(model.name == "")
        #expect(!stack.canUndo)
    }

    @Test func customBackendSetAfterAnchoringWiresAvailability() async {
        let model = LateBackendModel().withAnchor()
        let backend = StreamOnlyBackend()
        model.node.undoSystem.backend = backend

        model.name = "Alice"
        await expect(model.name == "Alice")
        await expect(model.node.undoSystem.canUndo)
        #expect(backend.pushed.value == 1)
    }
}

@Model private struct LateBackendModel {
    var name = ""

    func onActivate() {
        node.trackUndo()
    }
}

/// A backend without the internal synchronous observer, so availability goes through
/// the async stream.
private final class StreamOnlyBackend: UndoBackend, @unchecked Sendable {
    let pushed = LockIsolated(0)
    private let continuations = LockIsolated<[AsyncStream<UndoAvailability>.Continuation]>([])

    var availability: AsyncStream<UndoAvailability> {
        AsyncStream { cont in
            cont.yield(UndoAvailability(canUndo: pushed.value > 0))
            continuations.withValue { $0.append(cont) }
        }
    }

    func push(_ entry: ModelUndoEntry) {
        pushed.withValue { $0 += 1 }
        for cont in continuations.value { cont.yield(UndoAvailability(canUndo: true)) }
    }

    func undo() {}
    func redo() {}
}
