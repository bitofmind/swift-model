import Foundation
#if os(macOS)
import Darwin
#endif

// MARK: - Stall watchdog (set SWIFT_MODEL_STALL_SAMPLE_DIR to enable)
//
// A diagnostic for test processes that stop making progress and are then killed from
// outside (xcodebuild's per-test allowance, a CI step timeout), leaving no trace of where
// they were stuck. With `SWIFT_MODEL_STALL_SAMPLE_DIR` set, a plain thread (not the Swift
// cooperative pool, not a dispatch queue: either may be what is stuck) checks the process
// once a second and, when it looks stalled, runs `/usr/bin/sample` on it and writes the
// call stacks of every thread to a report in that directory.
//
// It looks stalled when any of these holds for `SWIFT_MODEL_STALL_SAMPLE_SECONDS`
// (default 90):
// - a `.modelTesting` test is still running,
// - a probe job sent to the cooperative pool has not run,
// - a probe block sent to the main queue has not run.
// A `[TRAIT timeout]` also asks for a report. At most 3 reports are written per process,
// spaced at least the threshold apart, except a timeout's.
//
// It only captures; it decides nothing and fails no test. macOS only (`sample`); elsewhere
// `shared` is nil. Off by default: without the variable nothing starts.

#if os(macOS)
final class _StallWatchdog: @unchecked Sendable {
    // @unchecked: every mutable field is guarded by `lock`. Reports are written outside it.

    static let shared: _StallWatchdog? = {
        let environment = ProcessInfo.processInfo.environment
        guard let directory = environment["SWIFT_MODEL_STALL_SAMPLE_DIR"], !directory.isEmpty else { return nil }
        var seconds: Double = 90
        if let value = environment["SWIFT_MODEL_STALL_SAMPLE_SECONDS"], let parsed = Double(value), parsed > 0 {
            seconds = parsed
        }
        return _StallWatchdog(directory: directory, thresholdNs: UInt64(seconds * 1_000_000_000), logsToStandardError: true)
    }()

    let directory: String
    let thresholdNs: UInt64
    let sampleSeconds: Int
    let maxReports: Int
    private let probes: Bool
    private let logsToStandardError: Bool
    private let sample: @Sendable (_ pid: pid_t, _ seconds: Int, _ outputPath: String) -> Int32

    private let lock = NSLock()
    private var tests: [Int: (name: String, startNs: UInt64, reported: Bool)] = [:]
    private var nextToken = 0
    private var reportsWritten = 0
    private var notBeforeNs: UInt64 = 0
    private var requests: [String] = []
    private var poolSentNs: UInt64?
    private var poolLastNs: UInt64?
    private var mainSentNs: UInt64?
    private var mainLastNs: UInt64?
    private var threadStarted = false

    /// - Parameter probes: send the cooperative-pool and main-queue probes. Off in tests that
    ///   drive `tick` with a made-up clock.
    /// - Parameter sample: writes the stacks of process `pid` to `outputPath`; `/usr/bin/sample`
    ///   unless a test stands in.
    init(
        directory: String, thresholdNs: UInt64, sampleSeconds: Int = 3, maxReports: Int = 3, probes: Bool = true, logsToStandardError: Bool = false,
        sample: @escaping @Sendable (_ pid: pid_t, _ seconds: Int, _ outputPath: String) -> Int32 = _StallWatchdog.runSample
    ) {
        self.directory = directory
        self.thresholdNs = thresholdNs
        self.sampleSeconds = sampleSeconds
        self.maxReports = maxReports
        self.probes = probes
        self.logsToStandardError = logsToStandardError
        self.sample = sample
    }

    /// A test started. Starts the watchdog thread on first use.
    func testStarted(name: String, nowNs: UInt64 = _stallNowNs(), startThread: Bool = true) -> Int {
        let (token, start): (Int, Bool) = lock.withLock {
            nextToken += 1
            tests[nextToken] = (name, nowNs, false)
            let start = startThread && !threadStarted
            if start { threadStarted = true }
            return (nextToken, start)
        }
        if start { startThread_() }
        return token
    }

    func testEnded(_ token: Int) {
        lock.withLock { _ = tests.removeValue(forKey: token) }
    }

    /// When each probe last ran, for tests.
    var lastProbeRuns: (pool: UInt64?, main: UInt64?) {
        lock.withLock { (poolLastNs, mainLastNs) }
    }

    /// Ask for a report at the next check, such as when a `[TRAIT timeout]` fires.
    func requestReport(reason: String) {
        lock.withLock { requests.append(reason) }
    }

    /// One check: send probes that aren't in flight, and write a report if the process looks
    /// stalled. Returns the report's path when one was written.
    @discardableResult
    func tick(nowNs: UInt64 = _stallNowNs()) -> String? {
        var sendPool = false
        var sendMain = false
        let reasons: [String]? = lock.withLock {
            if probes {
                if poolSentNs == nil { poolSentNs = nowNs; sendPool = true }
                if mainSentNs == nil { mainSentNs = nowNs; sendMain = true }
            }
            var reasons = requests
            let requested = !requests.isEmpty
            let due = tests.sorted(by: { $0.key < $1.key }).filter { !$0.value.reported && Self.elapsed(since: $0.value.startNs, nowNs) > thresholdNs }
            for (_, test) in due {
                reasons.append("test \(test.name) has run \(Self.seconds(Self.elapsed(since: test.startNs, nowNs)))")
            }
            if let sent = poolSentNs, Self.elapsed(since: sent, nowNs) > thresholdNs {
                reasons.append("a job sent to the Swift cooperative pool \(Self.seconds(Self.elapsed(since: sent, nowNs))) ago has not run")
            }
            if let sent = mainSentNs, Self.elapsed(since: sent, nowNs) > thresholdNs {
                reasons.append("a block sent to the main queue \(Self.seconds(Self.elapsed(since: sent, nowNs))) ago has not run")
            }
            guard !reasons.isEmpty, reportsWritten < maxReports, requested || nowNs >= notBeforeNs else { return nil }
            // Only now: a test due while reports are held back is reported by a later one.
            requests.removeAll()
            for (token, _) in due { tests[token]?.reported = true }
            reportsWritten += 1
            notBeforeNs = nowNs &+ thresholdNs
            return reasons
        }
        if sendPool {
            Task.detached(priority: .high) { [self] in
                lock.withLock { poolSentNs = nil; poolLastNs = _stallNowNs() }
            }
        }
        if sendMain {
            DispatchQueue.main.async { [self] in
                lock.withLock { mainSentNs = nil; mainLastNs = _stallNowNs() }
            }
        }
        guard let reasons else { return nil }
        return writeReport(reasons: reasons, nowNs: nowNs)
    }

    private func startThread_() {
        let thread = Thread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 1)
                tick()
            }
        }
        thread.name = "SwiftModel stall watchdog"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    private func writeReport(reasons: [String], nowNs: UInt64) -> String? {
        let pid = getpid()
        let (index, running, poolSent, poolLast, mainSent, mainLast) = lock.withLock {
            (reportsWritten, tests.values.sorted { $0.startNs < $1.startNs }, poolSentNs, poolLastNs, mainSentNs, mainLastNs)
        }
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let path = (directory as NSString).appendingPathComponent("swiftmodel-stall-\(pid)-\(index).txt")
        let samplePath = path + ".sample"

        func probeLine(_ name: String, sent: UInt64?, last: UInt64?) -> String {
            var line = "\(name): "
            if let sent { line += "probe in flight for \(Self.seconds(Self.elapsed(since: sent, nowNs)))" } else { line += "no probe in flight" }
            if let last { line += ", last ran \(Self.seconds(Self.elapsed(since: last, nowNs))) ago" } else { line += ", has not run yet" }
            return line
        }
        var header = "SwiftModel stall report \(index) for process \(pid) (\(ProcessInfo.processInfo.processName))\n"
        header += "Written \(ISO8601DateFormatter().string(from: Date())), threshold \(Self.seconds(thresholdNs)).\n\n"
        header += "Why:\n" + reasons.map { "  - \($0)\n" }.joined() + "\n"
        header += "Running .modelTesting tests (\(running.count)):\n"
        header += running.map { "  - \($0.name): \(Self.seconds(Self.elapsed(since: $0.startNs, nowNs)))\n" }.joined()
        header += "\n" + probeLine("Cooperative pool", sent: poolSent, last: poolLast) + "\n"
        header += probeLine("Main queue", sent: mainSent, last: mainLast) + "\n\n"
        header += "Below: `sample \(pid) \(sampleSeconds)`, the call stacks of every thread.\n\n"

        let status = sample(pid, sampleSeconds, samplePath)
        var body = (try? String(contentsOfFile: samplePath, encoding: .utf8)) ?? ""
        if body.isEmpty { body = "`sample` wrote nothing (exit status \(status)).\n" }
        try? FileManager.default.removeItem(atPath: samplePath)
        do {
            try (header + body).write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            FileHandle.standardError.write(Data("[SwiftModel stall watchdog] could not write \(path): \(error)\n".utf8))
            return nil
        }
        if logsToStandardError {
            FileHandle.standardError.write(Data("[SwiftModel stall watchdog] \(reasons.joined(separator: "; ")). Stacks written to \(path)\n".utf8))
        }
        return path
    }

    /// Runs `/usr/bin/sample` with `posix_spawn` and waits for it: no Foundation `Process`,
    /// whose completion handling goes through dispatch, which may be what is stuck.
    static func runSample(pid: pid_t, seconds: Int, outputPath: String) -> Int32 {
        let arguments = ["/usr/bin/sample", "\(pid)", "\(seconds)", "-mayDie", "-file", outputPath]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        defer { for pointer in argv { free(pointer) } }
        var child: pid_t = 0
        let spawned = posix_spawn(&child, arguments[0], nil, nil, argv, environ)
        guard spawned == 0 else { return -spawned }
        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1 && errno == EINTR {}
        return status
    }

    /// Time from `start` to `now`; zero when `start` is later (a test registered, or a probe
    /// answered, on another thread after this check read the clock).
    private static func elapsed(since start: UInt64, _ now: UInt64) -> UInt64 {
        now > start ? now - start : 0
    }

    private static func seconds(_ ns: UInt64) -> String {
        String(format: "%.1f s", Double(ns) / 1_000_000_000)
    }
}

func _stallNowNs() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds
}
#else
/// Not supported off macOS (`sample`): never created.
final class _StallWatchdog: Sendable {
    static let shared: _StallWatchdog? = nil
    func testStarted(name: String) -> Int { 0 }
    func testEnded(_ token: Int) {}
    func requestReport(reason: String) {}
}
#endif
