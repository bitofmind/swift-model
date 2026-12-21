import Foundation
import Testing
import ConcurrencyExtras
import Dependencies
@testable import SwiftModel

/// The rule `LockOrder` checks. The suite itself runs with `SWIFT_MODEL_LOCK_ORDER=trap`
/// (`scripts/test` and CI's macOS jobs), which applies it to every lock taken by every test.
struct LockOrderTests {
    private final class Lock {}

    private func held(_ lock: Lock, _ rank: LockRank) -> LockOrder.Held {
        LockOrder.Held(id: ObjectIdentifier(lock), rank: rank, depth: 1)
    }

    private func isOutOfOrder(_ rank: LockRank, _ lock: Lock, holding held: [LockOrder.Held]) -> Bool {
        LockOrder.isOutOfOrder(acquiring: rank, id: ObjectIdentifier(lock), holding: held)
    }

    @Test func takingLocksInOrderIsAllowed() {
        let test = Lock(), tree = Lock(), reference = Lock()
        #expect(!isOutOfOrder(.testAccess, test, holding: []))
        #expect(!isOutOfOrder(.tree, tree, holding: [held(test, .testAccess)]))
        #expect(!isOutOfOrder(.reference, reference, holding: [held(test, .testAccess), held(tree, .tree)]))
    }

    @Test func takingAnOuterLockLastIsOutOfOrder() {
        let test = Lock(), tree = Lock(), reference = Lock()
        #expect(isOutOfOrder(.testAccess, test, holding: [held(tree, .tree)]))
        #expect(isOutOfOrder(.tree, tree, holding: [held(reference, .reference)]))
        #expect(isOutOfOrder(.reference, reference, holding: [held(Lock(), .reference)]))
    }

    /// Both locks are recursive: whoever holds one can take it again at any point.
    @Test func reenteringAHeldLockIsAllowed() {
        let test = Lock(), tree = Lock()
        #expect(!isOutOfOrder(.testAccess, test, holding: [held(test, .testAccess), held(tree, .tree)]))
    }

    @Test func twoTreesAreAllowed() {
        #expect(!isOutOfOrder(.tree, Lock(), holding: [held(Lock(), .tree)]))
    }

    #if canImport(ObjectiveC)
    /// The bookkeeping behind the rule: what a thread holds, through re-entry and release.
    @Test func heldLocksFollowLockAndUnlock() {
        let outer = OrderedRecursiveLock(rank: .testAccess)
        let inner = OrderedRecursiveLock(rank: .tree)
        let before = threadLocals.heldLocks.count
        outer.withLock {
            inner.withLock {
                outer.withLock {
                    #expect(threadLocals.heldLocks.dropFirst(before).map(\.rank) == [.testAccess, .tree])
                    #expect(threadLocals.heldLocks.dropFirst(before).map(\.depth) == [2, 1])
                }
            }
            #expect(threadLocals.heldLocks.dropFirst(before).map(\.rank) == [.testAccess])
        }
        #expect(threadLocals.heldLocks.count == before)
    }
    #endif
}
