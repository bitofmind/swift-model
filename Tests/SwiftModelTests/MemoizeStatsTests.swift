#if canImport(Dispatch)
import Dispatch
import Testing
@testable import SwiftModel

/// `MemoizeStats`: the opt-in counters behind `SWIFT_MODEL_MEMOIZE_STATS`, here turned on per
/// tree with `.memoizeStats`. Each test uses its own memoize key, so its counts are its own.
@Suite(.serialized, .backgroundCallIsolation)
struct MemoizeStatsTests {
    @Test func backgroundReevaluationsNothingReadsAreUnread() async {
        let parent = withModelOptions(.memoizeStats) { StatsParent(child: StatsModel(key: "unread")).withAnchor() }
        let child = parent.child!
        #expect(child.doubled == 2)

        child.value = 2
        await idle()
        child.value = 3                 // the re-evaluation for 2 was never read
        await idle()
        #expect(counts("unread") == .init(first: 1, background: 2, unread: 1))

        parent.child = nil              // nor was the one for 3
        #expect(counts("unread") == .init(first: 1, background: 2, unread: 2))
    }

    @Test func aReadAfterEachReevaluationLeavesNoneUnread() async {
        let model = withModelOptions(.memoizeStats) { StatsModel(key: "read").withAnchor() }
        #expect(model.doubled == 2)
        for value in 2...4 {
            model.value = value
            await idle()
            #expect(model.doubled == value * 2)
        }
        // The next change settles whether the last re-evaluation was read. Hold its own
        // re-evaluation back, so it isn't counted yet.
        let blocker = blockQueue()
        model.value = 5
        #expect(counts("read") == .init(first: 1, background: 3))
        blocker.signal()
        await idle()
    }

    @Test func aReadBeforeTheReevaluationIsARecompute() async {
        let model = withModelOptions(.memoizeStats) { StatsModel(key: "recompute").withAnchor() }
        #expect(model.doubled == 2)

        let blocker = blockQueue()
        model.value = 2
        #expect(model.doubled == 4)
        blocker.signal()
        await idle()
        #expect(counts("recompute") == .init(first: 1, background: 1, readRecomputes: 1))
    }

    @Test func offByDefault() async {
        let model = StatsModel(key: "off").withAnchor()
        #expect(model.doubled == 2)
        model.value = 2
        await idle()
        model.value = 3
        #expect(MemoizeStats.snapshot()["StatsModel.off"] == nil)
    }

    @Test func reportSortsByUnreadTime() {
        let report = MemoizeStats.report([
            "A.cheap": .init(first: 1, background: 5, backgroundNanos: 5_000_000, unread: 4, unreadNanos: 4_000_000),
            "B.costly": .init(first: 1, background: 2, backgroundNanos: 40_000_000, unread: 1, unreadNanos: 20_000_000),
        ])
        let lines = report.split(separator: "\n")
        #expect(lines.count == 4)
        #expect(lines[1].hasPrefix("B.costly\t"))
        #expect(lines[2].hasPrefix("A.cheap\t"))
        #expect(lines[3] == "TOTAL\tfirst 2\tbackground 7 (45.0 ms)\tunread 5 (24.0 ms)\tread recomputes 0 (0.0 ms)")
    }

    /// The counts for one key, with the times zeroed (they vary).
    private func counts(_ key: String) -> MemoizeStats.Counts {
        var counts = MemoizeStats.snapshot()["StatsModel.\(key)"] ?? .init()
        counts.backgroundNanos = 0
        counts.unreadNanos = 0
        counts.readRecomputeNanos = 0
        return counts
    }

    /// Blocks this test's background queue until the returned semaphore is signalled.
    private func blockQueue() -> DispatchSemaphore {
        let blocker = DispatchSemaphore(value: 0)
        backgroundCall { _ = blocker.wait(timeout: .now() + 10) }
        return blocker
    }

    private func idle() async {
        await backgroundCall.waitUntilIdle(deadline: _monotonicNs() + 10_000_000_000)
    }
}

@Model private struct StatsModel {
    let key: String
    var value = 1

    var doubled: Int {
        node.memoize(for: key) { value * 2 }
    }
}

@Model private struct StatsParent {
    var child: StatsModel?
}
#endif
