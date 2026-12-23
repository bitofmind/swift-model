#if canImport(Dispatch)
import ConcurrencyExtras
import Dispatch
import Foundation
import Testing
@testable import SwiftModel

// Undo copies live state on whatever thread commits a change or undoes one, while other
// threads may be writing it. A copy taken without the tree's lock can read a value while it
// is being replaced, which is a crash, not just an old value.
@Suite struct UndoSnapshotLockTests {
    /// Copies while another thread holds the tree's lock, and says whether it waited for it.
    private func waitsForTheLock(of context: AnyContext, _ copy: @escaping @Sendable () -> Void) async -> Bool {
        let holding = DispatchSemaphore(value: 0)
        let released = LockIsolated(false)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                context.lock {
                    holding.signal()
                    // Long enough for the copy to finish if it doesn't take the lock. A slow
                    // machine can only hide the bug here, never fail a correct copy.
                    Thread.sleep(forTimeInterval: 0.1)
                    released.setValue(true)
                }
            }
            DispatchQueue.global().async {
                holding.wait()
                copy()
                continuation.resume(returning: released.value)
            }
        }
    }

    @Test func aCopyOfALiveModelWaitsForAWriter() async throws {
        let (host, anchor) = UslHost().returningAnchor()
        defer { withExtendedLifetime(anchor) {} }
        let child = host.child
        let context = try #require(host.context)
        #expect(await waitsForTheLock(of: context) { _ = child.initialCopy })
    }

    @Test func aCopyIsIndependentOfTheLiveModel() {
        let (host, anchor) = UslHost().returningAnchor()
        defer { withExtendedLifetime(anchor) {} }
        let copy = host.child.initialCopy
        host.child.value = 2
        #expect(copy.value == 1)
        #expect(copy.lifetime == .initial)
    }
}

@Model private struct UslChild {
    var value = 1
}

@Model private struct UslHost {
    var child = UslChild()
}
#endif
