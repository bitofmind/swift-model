#if canImport(Dispatch)
import Testing
import Foundation
import ConcurrencyExtras
@testable import SwiftModel

/// The spinners' shared state, and what the worker saw when it finished.
private final class SpinState: Sendable {
    let stop = LockIsolated(false)
    let anchoredAt = LockIsolated<Date?>(nil)
    let hitCapAt = LockIsolated<Date?>(nil)
    let finishedAt = LockIsolated<Date?>(nil)
    /// Recorded on the drain queue as the worker's last step completes: were the spinners
    /// still holding the pool? This is the verdict, independent of when the test body (on
    /// the pool itself) gets to run again.
    let finishedWhileSpinning = LockIsolated<Bool?>(nil)

    var isSpinning: Bool { !stop.value && hitCapAt.value == nil }
}

@Model private struct DrainWorker {
    var steps = 0
    let spin: SpinState

    func onActivate() {
        node.task {
            for _ in 0..<20 { steps += 1; await Task.yield() }
            spin.finishedWhileSpinning.setValue(spin.isSpinning)
            spin.finishedAt.setValue(Date())
        }
    }
}

/// CPU-busy test bodies fill the cooperative pool. The harness's drain queue must still
/// get a thread: `settle` waits on model jobs that run there, not on the pool.
/// Whether a task resuming from `Task.yield` goes straight back to its preferred executor.
/// Older Swift runtimes (macOS 15) enqueue it on the global executor first
/// (swiftlang/swift#74395), so a full pool delays the model's own work whatever the drain
/// queue's QoS, and this test's premise does not hold there.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
private func resumesStayOnTheTestExecutor() async -> Bool {
    let exec = _DrainTestExecutor()
    await Task(executorPreference: exec) {
        await Task.yield()
        await Task.yield()
    }.value
    return exec.enqueuesWhileBusy > 0
}

@Suite(.modelTesting(exhaustivity: .off))
struct DrainQueueStarvationTests {
    @Test func settleIsNotStarvedByBusyCooperativePool() async {
        // The drain queue runs above the pool only on OS 27 and later (see `_sharedDrainQueue`).
        guard #available(macOS 27.0, iOS 27.0, tvOS 27.0, watchOS 27.0, *),
              await resumesStayOnTheTestExecutor() else { return }
        let spin = SpinState()
        let running = LockIsolated(0)
        let spinnerCount = ProcessInfo.processInfo.activeProcessorCount * 2
        let spinners = (0..<spinnerCount).map { _ in
            Task.detached {
                // Busy for 10 ms at a time, yielding in between: the pool stays full of
                // runnable work, as with CPU-bound test bodies. Stops when told, or 10 s
                // after the worker was anchored. The cap only ends the test; it is not the
                // verdict. This test body runs on the same full pool, so how soon it gets
                // back to stop the spinners depends on load; the drain queue is judged on
                // whether the worker finished while they were still running.
                running.withValue { $0 += 1 }
                while !spin.stop.value {
                    if let anchored = spin.anchoredAt.value, Date().timeIntervalSince(anchored) > 10 {
                        spin.hitCapAt.withValue { $0 = $0 ?? Date() }
                        return
                    }
                    let sliceEnd = Date().addingTimeInterval(0.01)
                    while Date() < sliceEnd {}
                    await Task.yield()
                }
            }
        }

        // Anchor only once the pool is full, so the model's jobs queue behind it.
        while running.value < spinnerCount { await Task.yield() }
        spin.anchoredAt.setValue(Date())
        let worker = DrainWorker(spin: spin).withAnchor()
        await settle()
        let settledAt = Date()
        spin.stop.setValue(true)
        for spinner in spinners { await spinner.value }

        func ms(_ date: Date?) -> String {
            guard let date, let anchored = spin.anchoredAt.value else { return "never" }
            return String(format: "%.0f ms", date.timeIntervalSince(anchored) * 1000)
        }
        let timeline = "after anchoring: worker finished \(ms(spin.finishedAt.value)), settle returned \(ms(settledAt)), spinners hit their cap \(ms(spin.hitCapAt.value))"

        // Without a thread for the drain queue, the worker finishes only once the
        // spinners give the pool back.
        #expect(spin.finishedWhileSpinning.value == true, "\(timeline)")
        #expect(worker.steps == 20)
    }
}
#endif
