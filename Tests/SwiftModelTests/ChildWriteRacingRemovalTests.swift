#if canImport(Dispatch)
import ConcurrencyExtras
import Dispatch
import Foundation
import Testing
@testable import SwiftModel

// A write to a child-model property checks that its model is alive, then takes the locks. The
// model can be removed in between. The write must then do nothing: its model has no children
// left to replace, and a child added to it would never be torn down.

@Model private struct Leaf { let id: Int }
@Model private struct Parent {
    var child = Leaf(id: 0)
    var optional: Leaf? = Leaf(id: 0)
    var list = [Leaf(id: 0), Leaf(id: 1)]
}
@Model private struct Root { var parent: Parent? = Parent() }

@Suite(.modelTesting(exhaustivity: .off)) struct ChildWriteRacingRemovalTests {
    /// Holds the test's own lock while the write arrives, so that it waits between its check
    /// and the tree's lock, and removes the parent meanwhile.
    private func race(_ write: @escaping @Sendable (Parent) -> Void) async throws -> Context<Parent> {
        let root = Root().withAnchor()
        let parent = try #require(root.parent)
        let context = try #require(parent.context)
        let access = try #require(context.rootParent.modelAccess?.writeLockOwner)
        let done = LockIsolated(false)
        removeParent(of: root, holding: access) { write(parent); done.setValue(true) }
        try await waitUntil(done.value)
        return context
    }

    /// Not async: the lock belongs to the thread.
    private func removeParent(of root: Root, holding access: ModelAccess, while write: @escaping @Sendable () -> Void) {
        access.acquireWriteLock()
        defer { access.releaseWriteLock() }
        Thread.detachNewThread(write)
        Thread.sleep(forTimeInterval: 0.2)
        root.parent = nil
    }

    @Test func childModel() async throws {
        let context = try await race { $0.child = Leaf(id: 5) }
        #expect(context.children.isEmpty)
    }

    @Test func optionalChild() async throws {
        let context = try await race { $0.optional = Leaf(id: 5) }
        #expect(context.children.isEmpty)
    }

    @Test func collection() async throws {
        let context = try await race { $0.list = [Leaf(id: 5)] }
        #expect(context.children.isEmpty)
    }
}
#endif
