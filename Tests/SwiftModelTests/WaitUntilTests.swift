import ConcurrencyExtras
import Testing
import SwiftModel

/// The public `waitUntil { }` and `waitFor { }`.
@Suite(.modelTesting(exhaustivity: .off))
struct WaitUntilTests {
    @Test func returnsAtOnceWhenAlreadyTrue() async throws {
        let model = WaitModel().withAnchor()
        model.count = 3
        try await waitUntil { model.count == 3 }
        model.name = "a"
        let name = try await waitFor { model.name }
        #expect(name == "a")
    }

    @Test func waitsInsideAModel() async {
        let model = WaitModel().withAnchor()
        model.start()
        await settle()
        #expect(model.log.value == [])
        model.count = 1
        await settle()
        #expect(model.log.value == [])
        model.count = 2
        await settle()
        #expect(model.log.value == ["counted"])
        model.name = "a"
        await settle()
        #expect(model.log.value == ["counted", "a"])
    }

    @Test func returnsTheValueThatEndedTheWait() async throws {
        let model = WaitModel().withAnchor()
        let wait = Task { try await waitFor { model.name } }
        await settle()
        model.name = "first"
        model.name = "second"
        #expect(try await wait.value == "first")
    }

    @Test func seesAConditionThatIsTrueOnlyBriefly() async throws {
        let model = WaitModel().withAnchor()
        for _ in 0..<20 {
            let started = LockIsolated(false)
            let wait = Task { try await waitUntil { started.setValue(true); return model.count == 1 } }
            while !started.value { await Task.yield() }
            await settle()
            model.count = 1
            model.count = 0
            try await wait.value
        }
    }

    @Test func readsAMemoizedProperty() async throws {
        let model = WaitModel().withAnchor()
        let wait = Task { try await waitUntil { model.doubled == 4 } }
        await settle()
        model.count = 1
        model.count = 2
        try await wait.value
    }

    @Test func throwsWhenCancelledWhileWaiting() async {
        let model = WaitModel().withAnchor()
        let wait = Task { try await waitUntil { model.count == 1 } }
        await settle()
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
    }

    @Test func throwsWhenCancelledBeforeTheCall() async {
        let model = WaitModel().withAnchor()
        let wait = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await waitUntil { model.count == 0 }
        }
        await #expect(throws: CancellationError.self) { try await wait.value }
    }

    @Test func aWaitInANodeTaskEndsWithTheModel() async {
        let parent = WaitParent(child: WaitModel()).withAnchor()
        let log = parent.child!.log
        parent.child!.start()
        await settle()
        parent.child = nil
        await settle()
        #expect(log.value == ["cancelled"])
    }

    @Test func aWaitElsewhereOutlivesTheModelUntilCancelled() async {
        let parent = WaitParent(child: WaitModel()).withAnchor()
        let child = parent.child!
        let ended = LockIsolated(false)
        let wait = Task {
            defer { ended.setValue(true) }
            try await waitUntil { child.count == 1 }
        }
        await settle()
        parent.child = nil
        await settle()
        #expect(!ended.value)
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
    }

    @Test func isAliveEndsAWaitWhenTheModelIsRemoved() async throws {
        let parent = WaitParent(child: WaitModel()).withAnchor()
        let child = parent.child!
        let wait = Task { try await waitUntil { child.count == 1 || !child.isAlive } }
        await settle()
        parent.child = nil
        try await wait.value
    }
}

@Model private struct WaitParent {
    var child: WaitModel?
}

@Model private struct WaitModel {
    var count = 0
    var name: String?
    let log = LockIsolated<[String]>([])
    var doubled: Int { node.memoize(for: "doubled") { count * 2 } }
    var isAlive: Bool { node.isAlive }

    func start() {
        node.task {
            do {
                try await waitUntil { count == 2 }
                log.withValue { $0.append("counted") }
                let name = try await waitFor { name }
                log.withValue { $0.append(name) }
            } catch {
                log.withValue { $0.append("cancelled") }
            }
        }
    }
}
