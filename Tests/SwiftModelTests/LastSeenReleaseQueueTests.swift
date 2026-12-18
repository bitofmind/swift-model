import Testing
@testable import SwiftModel
import ConcurrencyExtras

/// `LastSeenReleaseQueue` releases removed models' last-seen state outside tests. Test
/// processes release at scope end instead, so the queue is tested on its own here.
struct LastSeenReleaseQueueTests {
    @Test func releasesRunOncePastTheirDeadlineInOrder() {
        let clock = LockIsolated<UInt64>(0)
        let queue = LastSeenReleaseQueue(timeToLive: 2, now: { clock.value }, drainsOnItsOwn: false)
        let released = LockIsolated<[Int]>([])

        queue.schedule { released.withValue { $0.append(1) } }
        clock.setValue(500_000_000)
        queue.schedule { released.withValue { $0.append(2) } }

        #expect(queue.drainDue() == 2_000_000_000 - 500_000_000)
        #expect(released.value == [])

        clock.setValue(2_000_000_000)
        #expect(queue.drainDue() == 500_000_000)
        #expect(released.value == [1])

        clock.setValue(3_000_000_000)
        #expect(queue.drainDue() == nil)
        #expect(released.value == [1, 2])
        #expect(queue.pendingCount == 0)

        // A drained queue takes new entries.
        queue.schedule { released.withValue { $0.append(3) } }
        clock.setValue(5_000_000_000)
        #expect(queue.drainDue() == nil)
        #expect(released.value == [1, 2, 3])
    }

    @Test func manyRemovalsShareOneQueue() {
        let clock = LockIsolated<UInt64>(0)
        let queue = LastSeenReleaseQueue(timeToLive: 2, now: { clock.value }, drainsOnItsOwn: false)
        let count = LockIsolated(0)

        for i in 0..<10_000 {
            clock.setValue(UInt64(i))
            queue.schedule { count.withValue { $0 += 1 } }
        }
        clock.setValue(2_000_000_000 + 4_999)
        #expect(queue.drainDue() == 1)
        #expect(count.value == 5_000)
        #expect(queue.pendingCount == 5_000)

        clock.setValue(2_000_000_000 + 10_000)
        #expect(queue.drainDue() == nil)
        #expect(count.value == 10_000)
    }

    @Test func drainsOnItsOwn() async throws {
        let queue = LastSeenReleaseQueue(timeToLive: 0.01)
        let released = LockIsolated(false)
        queue.schedule { released.setValue(true) }
        try await waitUntil(released.value)
        #expect(queue.pendingCount == 0)
    }
}
