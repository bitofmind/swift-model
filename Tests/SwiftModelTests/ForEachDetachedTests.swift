import ConcurrencyExtras
import Testing
import SwiftModel

private enum Caller {
    @TaskLocal static var name = "none"
}

@Model
private struct DetachedForEachModel {
    var received: [String] = []

    /// Each element is the caller's task-local value as seen by the task that iterates the
    /// sequence: an unfolding stream runs its closure in the task that asks for the element.
    func start(cancelPrevious: Bool, isDetached: Bool) {
        let isFinished = LockIsolated(false)
        let sequence = AsyncStream<String>(unfolding: {
            isFinished.withValue { finished in
                defer { finished = true }
                return finished ? nil : Caller.name
            }
        })
        Caller.$name.withValue("caller") {
            _ = node.forEach(sequence, cancelPrevious: cancelPrevious, isDetached: isDetached) { value in
                received.append(value)
            }
        }
    }
}

@Suite(.modelTesting)
struct ForEachDetachedTests {
    @Test(arguments: [false, true])
    func detachedDoesNotInheritTheCallersTaskLocals(cancelPrevious: Bool) async {
        let model = DetachedForEachModel().withAnchor()
        model.start(cancelPrevious: cancelPrevious, isDetached: true)
        await expect(model.received == ["none"])
    }

    @Test(arguments: [false, true])
    func attachedInheritsTheCallersTaskLocals(cancelPrevious: Bool) async {
        let model = DetachedForEachModel().withAnchor()
        model.start(cancelPrevious: cancelPrevious, isDetached: false)
        await expect(model.received == ["caller"])
    }
}
