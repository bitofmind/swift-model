import Testing
import ConcurrencyExtras
@testable import SwiftModel

// Reports about how code used a model are raised inside SwiftModel. They name the
// property, the model work the code ran in, and (on Apple platforms) the calling stack,
// and inside model work they are recorded at that work's call site.

@Model private struct UseRoot {
    var child: UseChild? = UseChild()

    /// A parent's `forEach` writing a child it looked up earlier. `line:` pins the call
    /// site the report should point at.
    func writeEach(_ names: AsyncStream<String>, to child: UseChild) {
        node.forEach(names, line: 4242) { name in
            child.name = name
        }
    }

    /// Model work starting work on a model that was never anchored.
    func startTask(on child: UseChild) {
        node.task(line: 4343) {
            child.node.task {}
        }
    }
}

@Model private struct UseChild {
    var name = "child"
}

@Suite(.modelTesting(exhaustivity: .off))
struct ModelUseDiagnosticsTests {
    @Test func removedWriteIsRecordedAtTheTaskSite() async {
        let root = UseRoot().withAnchor()
        let child = root.child!
        root.child = nil
        let (names, continuation) = AsyncStream.makeStream(of: String.self)
        let line = LockIsolated<Int?>(nil)

        await withKnownIssue {
            root.writeEach(names, to: child)
            continuation.yield("late")
            await settle()
        } matching: { issue in
            guard issue.description.contains("Modifying a removed `UseChild` model (`name`)") else { return false }
            line.setValue(issue.sourceLocation?.line)
            return true
        }
        continuation.finish()
        #expect(line.value == 4242)
    }

    @Test func frozenCopyWriteNamesTheProperty() {
        let model = UseChild().withAnchor()
        let frozen = model.frozenCopy

        withKnownIssue {
            frozen.name = "late"
        } matching: { issue in
            issue.description.contains("Modifying a frozen copy of `UseChild` (`name`)")
        }
    }

    @Test func unanchoredCallNamesTheModelWork() async {
        let root = UseRoot().withAnchor()
        let description = LockIsolated("")
        let line = LockIsolated<Int?>(nil)

        await withKnownIssue {
            root.startTask(on: UseChild())
            await settle()
        } matching: { issue in
            guard issue.description.contains("on an unanchored `UseChild` node") else { return false }
            description.setValue(issue.description)
            line.setValue(issue.sourceLocation?.line)
            return true
        }
        #expect(description.value.contains("Called from task"))
        #expect(description.value.contains("of UseRoot"))
        #expect(line.value == 4343)
    }

    @Test func outsideModelWorkThereIsNoTaskLine() {
        let root = UseRoot().withAnchor()
        let child = root.child!
        root.child = nil
        let description = LockIsolated("")

        withKnownIssue {
            child.name = "late"
        } matching: { issue in
            description.setValue(issue.description)
            return issue.description.contains("Modifying a removed `UseChild` model (`name`)")
        }
        #expect(!description.value.contains("Written from"))
    }
}
