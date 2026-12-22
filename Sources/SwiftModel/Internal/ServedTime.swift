import Foundation
#if canImport(Dispatch)
import Dispatch
#endif

// MARK: - Served time
//
// Every "nothing has happened for N seconds" verdict of the test harness has the same
// question to answer: is the test stuck, or has the machine not got round to it? Real time
// can't tell them apart, so the limits were multiplied by a guess (SWIFT_MODEL_TIMEOUT_SCALE)
// wherever a machine was slow.
//
// Served time can. While anyone waits, small probes go round the places test work runs: the
// Swift concurrency pool, the test executor's queue and the main thread. Served time moves
// only when a whole round has come back, by the time the round took but never by more than
// `maxCreditNs`. On an idle machine it keeps up with real time. On an overloaded one, where a
// round takes seconds, it moves by a tenth of a second per round: "30 seconds" then means that
// the test got at least 300 turns and did nothing with any of them.
//
// A place whose thread is itself stuck must not stop time, or the hang would hide itself. The
// main thread is left out of a round while it uses no CPU. A stuck pool or queue does stop
// served time, and the limits in real time (the trait's ceiling, the allowance) end the test.

final class _ServedTime: @unchecked Sendable {
    // @unchecked: every mutable field is guarded by `lock`.
    static let shared = _ServedTime()

    /// Pause between two rounds.
    static let intervalNs: UInt64 = 50_000_000
    /// The most one round may add.
    static let maxCreditNs: UInt64 = 100_000_000

    #if canImport(Dispatch)
    typealias Probe = @Sendable (_ done: @escaping @Sendable () -> Void) -> Void

    private let lock = NSLock()
    private let probes: [Probe]
    private var users = 0
    private var running = false
    private var servedNs: UInt64 = 0

    /// - Parameter probes: places that must answer in every round; the real ones unless a test
    ///   stands in.
    init(probes: [Probe] = _ServedTime.realProbes) {
        self.probes = probes
    }

    var nowNs: UInt64 { lock.withLock { servedNs } }

    fileprivate func begin() {
        let start = lock.withLock { () -> Bool in
            users += 1
            defer { running = true }
            return !running
        }
        if start { round(startNs: DispatchTime.now().uptimeNanoseconds) }
    }

    fileprivate func end() { lock.withLock { users -= 1 } }

    private func round(startNs: UInt64) {
        let next = startNs &+ Self.intervalNs
        _ = GlobalTickScheduler.shared.schedule(deadlineNs: next) { [self] in
            let remaining = LockedCount(probes.count) { [self] in
                let now = DispatchTime.now().uptimeNanoseconds
                let goOn = lock.withLock { () -> Bool in
                    servedNs &+= min(now &- startNs, Self.maxCreditNs)
                    running = users > 0
                    return running
                }
                if goOn { round(startNs: now) }
            }
            for probe in probes { probe { remaining.countDown() } }
        }
    }

    private final class LockedCount: @unchecked Sendable {
        private let lock = NSLock()
        private var count: Int
        private let whenZero: @Sendable () -> Void
        init(_ count: Int, whenZero: @escaping @Sendable () -> Void) {
            self.count = count
            self.whenZero = whenZero
        }
        func countDown() {
            let zero = lock.withLock { () -> Bool in count -= 1; return count == 0 }
            if zero { whenZero() }
        }
    }

    static let realProbes: [Probe] = [
        { done in Task.detached { done() } },
        { done in _testDrainQueueProbe(done) },
        { done in _MainThreadProbe.shared.send(done) },
    ]
    #else
    var nowNs: UInt64 { _drainMonotonicNs() }
    fileprivate func begin() {}
    fileprivate func end() {}
    #endif
}

#if canImport(Dispatch)
/// Asks the main thread to answer, unless it is stuck: a probe already waiting there while the
/// thread uses no CPU is answered at once.
private final class _MainThreadProbe: @unchecked Sendable {
    static let shared = _MainThreadProbe()
    private let lock = NSLock()
    private var waiting: [@Sendable () -> Void] = []
    private var sent = false
    private var thread: pthread_t?
    private var lastCPUNs: UInt64?

    func send(_ done: @escaping @Sendable () -> Void) {
        let send = lock.withLock { () -> Bool in
            waiting.append(done)
            defer { sent = true }
            return !sent
        }
        if send {
            DispatchQueue.main.async { [self] in
                let answered = lock.withLock { () -> [@Sendable () -> Void] in
                    thread = pthread_self()
                    sent = false
                    defer { waiting = [] }
                    return waiting
                }
                for done in answered { done() }
            }
        }
        scheduleStuckCheck()
    }

    /// A second without an answer and without CPU use: stuck, not slow.
    private func scheduleStuckCheck() {
        _ = GlobalTickScheduler.shared.schedule(deadlineNs: DispatchTime.now().uptimeNanoseconds &+ 1_000_000_000) { [self] in
            let (stuck, checkAgain) = lock.withLock { () -> ([@Sendable () -> Void], Bool) in
                guard !waiting.isEmpty else { lastCPUNs = nil; return ([], false) }
                let cpuNs = thread.flatMap(_threadCPUTimeNs)
                defer { lastCPUNs = cpuNs }
                guard let cpuNs, let lastCPUNs, cpuNs == lastCPUNs else { return ([], true) }
                defer { waiting = [] }
                return (waiting, false)
            }
            for done in stuck { done() }
            if checkAgain { scheduleStuckCheck() }
        }
    }
}
#endif

/// Measures served time from its creation, and keeps `_ServedTime` running until it goes away.
final class _ServedStopwatch: @unchecked Sendable {
    // @unchecked: every mutable field is guarded by `lock`.
    private let time: _ServedTime
    private let lock = NSLock()
    private var startNs: UInt64
    private var lastActivityNs: UInt64 = 0

    init(_ time: _ServedTime = .shared) {
        self.time = time
        time.begin()
        startNs = time.nowNs
    }

    deinit { time.end() }

    var elapsedNs: UInt64 { lock.withLock { time.nowNs &- startNs } }

    /// Served time since `activityNs` (real time) last changed, or since the start.
    func quietNs(lastActivity activityNs: UInt64) -> UInt64 {
        lock.withLock {
            let now = time.nowNs
            if activityNs != lastActivityNs {
                lastActivityNs = activityNs
                startNs = now
            }
            return now &- startNs
        }
    }
}
