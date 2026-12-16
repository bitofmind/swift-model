#if os(macOS)
import Testing
import Foundation
@testable import SwiftModel

// `_StallWatchdog` (SWIFT_MODEL_STALL_SAMPLE_DIR): when a test process looks stalled, it
// writes the stacks of every thread to a report. These tests drive `tick` with a made-up
// clock, so no test waits for the threshold, and stand in for `/usr/bin/sample` except
// in `realSampleCapturesThisProcess`.

private let second: UInt64 = 1_000_000_000

private func scratchDirectory() -> String {
    (NSTemporaryDirectory() as NSString).appendingPathComponent("stall-watchdog-\(UUID().uuidString)")
}

/// Stands in for `sample`: writes a marker instead of stacks.
private let stubSample: @Sendable (pid_t, Int, String) -> Int32 = { _, _, path in
    try? "STUB STACKS\n".write(toFile: path, atomically: true, encoding: .utf8)
    return 0
}

@Suite struct StallWatchdogTests {
    @Test func reportsATestRunningPastTheThreshold() throws {
        let directory = scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let watchdog = _StallWatchdog(directory: directory, thresholdNs: 90 * second, probes: false, sample: stubSample)
        _ = watchdog.testStarted(name: "Module/Suite.stuck()", nowNs: 1_000 * second, startThread: false)
        _ = watchdog.testStarted(name: "Module/Suite.fresh()", nowNs: 1_080 * second, startThread: false)

        #expect(watchdog.tick(nowNs: 1_089 * second) == nil)
        let path = try #require(watchdog.tick(nowNs: 1_091 * second))
        let report = try String(contentsOfFile: path, encoding: .utf8)
        #expect(report.contains("test Module/Suite.stuck() has run 91.0 s"))
        #expect(!report.contains("test Module/Suite.fresh() has run"))
        #expect(report.contains("Running .modelTesting tests (2):"))
        #expect(report.contains("STUB STACKS"))
        #expect(!FileManager.default.fileExists(atPath: path + ".sample"))
    }

    @Test func aTestIsReportedOnceAndEndedTestsAreForgotten() {
        let directory = scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let watchdog = _StallWatchdog(directory: directory, thresholdNs: 10 * second, probes: false, sample: stubSample)
        let token = watchdog.testStarted(name: "a()", nowNs: 0, startThread: false)
        #expect(watchdog.tick(nowNs: 11 * second) != nil)
        // Still running, already reported: nothing new.
        #expect(watchdog.tick(nowNs: 30 * second) == nil)
        watchdog.testEnded(token)
        _ = watchdog.testStarted(name: "b()", nowNs: 30 * second, startThread: false)
        #expect(watchdog.tick(nowNs: 35 * second) == nil)
        #expect(watchdog.tick(nowNs: 41 * second) != nil)
    }

    /// A test that registers on another thread just after a check read the clock starts
    /// "after" that check; it must not read as having run for ~584 years.
    @Test func aTestStartedAfterTheCheckIsNotDue() {
        let directory = scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let watchdog = _StallWatchdog(directory: directory, thresholdNs: 10 * second, probes: false, sample: stubSample)
        _ = watchdog.testStarted(name: "late()", nowNs: 100 * second, startThread: false)
        #expect(watchdog.tick(nowNs: 99 * second) == nil)
    }

    @Test func reportsAreSpacedAndCapped() {
        let directory = scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let watchdog = _StallWatchdog(directory: directory, thresholdNs: 10 * second, maxReports: 2, probes: false, sample: stubSample)
        _ = watchdog.testStarted(name: "a()", nowNs: 0, startThread: false)
        _ = watchdog.testStarted(name: "b()", nowNs: 1 * second, startThread: false)
        _ = watchdog.testStarted(name: "c()", nowNs: 30 * second, startThread: false)
        #expect(watchdog.tick(nowNs: 12 * second) != nil)   // a and b together
        _ = watchdog.testStarted(name: "d()", nowNs: 3 * second, startThread: false)
        #expect(watchdog.tick(nowNs: 14 * second) == nil)   // d is due, but too soon after the last report
        #expect(watchdog.tick(nowNs: 23 * second) != nil)   // d
        #expect(watchdog.tick(nowNs: 50 * second) == nil)   // c is due, but the cap is reached
    }

    @Test func aRequestIsReportedAtOnce() throws {
        let directory = scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let watchdog = _StallWatchdog(directory: directory, thresholdNs: 90 * second, probes: false, sample: stubSample)
        watchdog.requestReport(reason: "[TRAIT timeout] test=\"x()\"")
        let path = try #require(watchdog.tick(nowNs: 5 * second))
        #expect(try String(contentsOfFile: path, encoding: .utf8).contains("[TRAIT timeout] test=\"x()\""))
    }

    /// The probes are answered in a healthy test process: neither the cooperative pool nor
    /// the main queue would otherwise be reported stalled by every long run.
    @Test func probesAreAnsweredInAHealthyProcess() async throws {
        let directory = scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let watchdog = _StallWatchdog(directory: directory, thresholdNs: 90 * second, sample: stubSample)
        #expect(watchdog.tick() == nil)
        try await waitUntil(watchdog.lastProbeRuns.pool != nil && watchdog.lastProbeRuns.main != nil)
    }

    /// A probe that does not run within the threshold is reported. The test holds the main
    /// thread for its whole body, so the main-queue probe cannot run before the second check,
    /// made 91 s later by the made-up clock.
    @MainActor @Test func anUnansweredMainQueueProbeIsReported() throws {
        let directory = scratchDirectory()
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let watchdog = _StallWatchdog(directory: directory, thresholdNs: 90 * second, sample: stubSample)
        let now = _stallNowNs()
        #expect(watchdog.tick(nowNs: now) == nil)
        let path = try #require(watchdog.tick(nowNs: now + 91 * second))
        let report = try String(contentsOfFile: path, encoding: .utf8)
        #expect(report.contains("a block sent to the main queue 91.0 s ago has not run"))
        #expect(report.contains("Main queue: probe in flight for 91.0 s, has not run yet"))
    }

    /// The real `sample`, run the way the watchdog runs it, captures a process's stacks. It
    /// samples a child process: sampling this one would pause every thread of the test run
    /// while `sample` walks them, which under TSan pushed parallel tests past their timeouts.
    @Test func realSampleCapturesAProcess() throws {
        let directory = scratchDirectory()
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        var child: pid_t = 0
        let arguments = ["/bin/sleep", "30"]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { for pointer in argv { free(pointer) } }
        try #require(posix_spawn(&child, arguments[0], nil, nil, &argv, environ) == 0)
        defer {
            kill(child, SIGKILL)
            var status: Int32 = 0
            waitpid(child, &status, 0)
        }
        let path = (directory as NSString).appendingPathComponent("child.sample")
        let status = _StallWatchdog.runSample(pid: child, seconds: 1, outputPath: path)
        let report = try String(contentsOfFile: path, encoding: .utf8)
        #expect(status == 0)
        #expect(report.contains("Call graph:"), "\(report.prefix(2_000))")
    }
}
#endif
