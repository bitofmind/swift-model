#if canImport(Dispatch)
import ConcurrencyExtras
import Dispatch
import Foundation
import IssueReporting
import Testing
@testable import SwiftModel

// A test that hangs fails early and says where it was stuck: `watchdogActivityNs`,
// `_TestWaitLog` and SWIFT_MODEL_TEST_ALLOWANCE.

@Model private struct Blocker {
    var started = false
    func block(on semaphore: DispatchSemaphore) {
        node.task {
            started = true
            blockThread(on: semaphore)
        }
    }
    func spin(until stop: LockIsolated<Bool>) {
        node.task {
            started = true
            while !stop.value {}
        }
    }
}

/// `wait()` itself is unavailable in async code, for the reason this test needs it.
private func blockThread(on semaphore: DispatchSemaphore) { semaphore.wait() }

private final class Timing: Sendable {
    let startNs = DispatchTime.now().uptimeNanoseconds
    var seconds: Double { Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e9 }
}

@Suite(.modelTesting(exhaustivity: .off)) struct HangReportTests {
    /// A blocked job goes quiet, though it never finishes and `activityNs` calls it busy.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func aBlockedTaskIsNotActivity() async throws {
        let executor = try #require(_TestExecutorBox.current as? _DrainTestExecutor)
        let semaphore = DispatchSemaphore(value: 0)
        defer { semaphore.signal() }
        let model = Blocker().withAnchor()
        model.block(on: semaphore)
        try await waitUntil(model.started)
        // Two looks: the first sees the CPU the task used to get here.
        try await waitUntil(executor.blockedJobsDescription(forAtLeast: 0.5) != nil)
        let now = DispatchTime.now().uptimeNanoseconds
        #expect(now - executor.watchdogActivityNs >= 400_000_000)
        #expect(executor.activityNs >= now)
        let description = try #require(executor.blockedJobsDescription(forAtLeast: 0.5))
        #expect(description.contains("A model task started at SwiftModelTests/HangReportTests.swift:"))
        #expect(description.contains("is blocking its thread"))
    }

    /// A task that computes without a pause is active: slow is not stuck.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func aComputingTaskIsActivity() async throws {
        let executor = try #require(_TestExecutorBox.current as? _DrainTestExecutor)
        let stop = LockIsolated(false)
        defer { stop.setValue(true) }
        let model = Blocker().withAnchor()
        model.spin(until: stop)
        try await waitUntil(model.started)
        for _ in 0..<5 {
            _ = executor.watchdogActivityNs
            try await Task.sleep(nanoseconds: 100_000_000)
            #expect(executor.blockedJobsDescription(forAtLeast: 0.5) == nil)
        }
    }

    /// The whole chain: `settle()` waits for a blocked task, the test times out, and the
    /// failure names both. (That it is the window that ends it and not the ceiling follows from
    /// `aBlockedTaskIsNotActivity`. It isn't asserted here: with a window of only one second, a
    /// machine 20 times too slow reaches the ceiling's limit in real time first.)
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func aDeadlockSaysWhereItIs() async throws {
        let executor = try #require(_TestExecutorBox.current as? _DrainTestExecutor)
        let semaphore = DispatchSemaphore(value: 0)
        defer { semaphore.signal() }
        let model = Blocker().withAnchor()
        let log = _TestWaitLog()
        let stuck = LockIsolated("")
        let line = LockIsolated<UInt>(0)
        try await withKnownIssue {
            _ = try await _withTestTimeout(
                seconds: 1, testTag: "blocked", activityProbe: { executor.watchdogActivityNs },
                stuckDescription: {
                    stuck.setValue(log.description + "\n" + (executor.blockedJobsDescription(forAtLeast: 0.5) ?? ""))
                    return stuck.value
                }
            ) {
                await _TestWaitLog.$current.withValue(log) {
                    model.block(on: semaphore)
                    line.setValue(#line); await settle()
                }
            }
        } matching: { issue in
            issue.error is _TestTimeoutError || issue.comments.contains { $0.rawValue.contains("is blocking its thread") }
        }
        #expect(stuck.value.contains("The test was waiting in settle at SwiftModelTests/HangReportTests.swift:\(line.value)"), "\(stuck.value)")
        #expect(stuck.value.contains("A model task started at SwiftModelTests/HangReportTests.swift:"), "\(stuck.value)")
    }

    /// With an outside limit, a test that is active the whole time still fails before it.
    @Test func theAllowanceFailsATestThatIsStillBusy() async throws {
        let timing = Timing()
        try await withKnownIssue { () async throws in
            _ = try await _withTestTimeout(
                seconds: 60, testTag: "busy", activityProbe: { DispatchTime.now().uptimeNanoseconds },
                allowanceSeconds: 2, stuckDescription: { "STUCK HERE" }
            ) {
                try await Task.sleep(nanoseconds: 100_000_000_000)
            }
        } matching: { issue in
            issue.error is _TestTimeoutError
                || issue.comments.contains { $0.rawValue.contains("SWIFT_MODEL_TEST_ALLOWANCE") && $0.rawValue.contains("STUCK HERE") }
        }
        #expect(timing.seconds >= 1.5)
    }

    /// A test that was active for a while and then went quiet says how long it ran, not only
    /// how long it was quiet.
    @Test func theTimeoutSaysHowLongTheTestRan() async throws {
        let startNs = DispatchTime.now().uptimeNanoseconds
        do {
            try await _withTestTimeout(
                seconds: 0.2, testTag: "late", reportIssueOnTimeout: false,
                activityProbe: { min(DispatchTime.now().uptimeNanoseconds, startNs + 1_000_000_000) }
            ) {
                try await Task.sleep(nanoseconds: 100_000_000_000)
            }
            Issue.record("expected a timeout")
        } catch let error as _TestTimeoutError {
            // Not which limit ended it: with a window this short, a machine 20 times too slow
            // reaches the ceiling's limit in real time first (see `aDeadlockSaysWhereItIs`).
            #expect(error.seconds == 0.2)
            #expect(error.elapsedSeconds >= 1.1)
        }
        let error = _TestTimeoutError(testTag: "t", kind: .window, seconds: 30, elapsedSeconds: 412.3)
        #expect("\(error)" == "Test \"t\" timed out after 412 s: the limit is 30.0 s without activity")
    }

    /// The message for a process too stuck to record a failure: written at its deadline from
    /// the timer's thread, and not at all once the test has ended or failed normally.
    @Test func theLastResortReportIsWrittenUnlessDisarmed() async throws {
        let written = LockIsolated<[String]>([])
        let now = DispatchTime.now().uptimeNanoseconds
        let disarmed = _LastResortReport(), armed = _LastResortReport()
        disarmed.arm(deadlineNs: now + 50_000_000, write: { text in written.withValue { $0.append(text) } }) { "disarmed" }
        armed.arm(deadlineNs: now + 100_000_000, write: { text in written.withValue { $0.append(text) } }) { "armed" }
        disarmed.disarm()
        try await waitUntil(!written.value.isEmpty)
        armed.disarm()
        #expect(written.value == ["armed"])
    }

    @Test func theFailureComesAheadOfTheAllowance() {
        #expect(ModelTestingTraitOptions.deadline(aheadOfAllowance: 120) == 110)
        #expect(ModelTestingTraitOptions.deadline(aheadOfAllowance: 10) == 8)
    }

    @Test func theWaitLogNamesEveryWaitAndForgetsFinishedOnes() {
        let log = _TestWaitLog()
        _TestWaitLog.$current.withValue(log) {
            let first = _TestWaitLog.begin("expect", at: "M/A.swift:1")
            let second = _TestWaitLog.begin("a test clock's advance")
            #expect(log.description.hasPrefix("The test was waiting in expect at M/A.swift:1 (0.0 s), in a test clock's advance (0.0 s)"))
            first()
            #expect(!log.description.contains("A.swift"))
            second()
            #expect(log.description.contains("The test was not in expect"))
        }
    }
}
#endif
