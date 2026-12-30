import Testing
@testable import SwiftModel

/// Before iOS 18 and macOS 15 the Swift runtime aborts the process when a task-local is bound
/// in the body of `withTaskGroup`, also by synchronous code called from it. Reading a memoized
/// value, writing an observed property, a transaction and a synchronous `ifAlive` must bind none.
///
/// Newer runtimes accept the binding, so all tests but the last check it indirectly on every OS: a
/// task inherits the task-locals bound where it starts, but no thread-local state. The last
/// test aborts only on an older runtime.
@Suite(.modelTesting(exhaustivity: .off))
struct TaskGroupBodyTests {
    @Test func theActiveAccessIsNotATaskLocal() async {
        let access = ModelAccess(useWeakReference: false)
        let (inScope, task) = usingActiveAccess(access) {
            (ModelAccess.active === access, Task { ModelAccess.active == nil })
        }
        #expect(inScope)
        #expect(ModelAccess.active == nil)
        #expect(await task.value)
    }

    @Test func aTransactionBindsNoTaskLocal() async {
        let model = GroupModel().withAnchor()
        let (inScope, task) = model.node.transaction {
            (ModelAccess.isInModelTaskContext, Task { ModelAccess.isInModelTaskContext })
        }
        #expect(inScope)
        #expect(!ModelAccess.isInModelTaskContext)
        #expect(await !task.value)
    }

    @Test func aSynchronousIfAliveBindsNoTaskLocal() async throws {
        let model = GroupModel().withAnchor()
        let (inScope, task) = try #require(model.ifAlive {
            (AliveScope.current != nil, Task { AliveScope.current == nil })
        })
        #expect(inScope)
        #expect(AliveScope.current == nil)
        #expect(await task.value)
    }

    @Test func aModelCanBeUsedInTheBodyOfATaskGroup() async {
        let model = GroupModel().withAnchor()
        await withTaskGroup(of: Int.self) { group in
            for value in 1...3 { group.addTask { value } }
            for await value in group {
                model.count += value
                model.node.transaction { model.count += value }
                #expect(model.doubled == model.count * 2)
                #expect(model.ifAlive { value } == value)
            }
        }
        #expect(model.count == 12)
        await expect(model.seen == 12)
    }
}

@Model private struct GroupModel {
    var count = 0
    var seen = 0
    var doubled: Int { node.memoize(for: "doubled") { count * 2 } }

    /// Synchronous, so it calls the synchronous `node.ifAlive`; an async test gets the async one.
    func ifAlive<R>(_ body: () -> R) -> R? { node.ifAlive(body) }

    func onActivate() {
        node.forEach(Observed { count }) { seen = $0 }
    }
}
