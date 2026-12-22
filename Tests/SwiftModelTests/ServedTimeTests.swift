#if canImport(Dispatch)
import ConcurrencyExtras
import Dispatch
import Testing
@testable import SwiftModel

// `_ServedTime`: "nothing happened for N seconds" counts only time in which the machine gave
// the test its turns.

@Suite struct ServedTimeTests {
    /// While a probe is unanswered, time stands still, however long that is. The answer is
    /// worth one round, not the wait.
    @Test func timeStandsStillUntilTheMachineAnswers() async throws {
        let unanswered = LockIsolated<[@Sendable () -> Void]>([])
        let time = _ServedTime(probes: [{ done in unanswered.withValue { $0.append(done) } }])
        let stopwatch = _ServedStopwatch(time)
        try await waitUntil(unanswered.count == 1)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(stopwatch.elapsedNs == 0)
        unanswered[0]()
        #expect(stopwatch.elapsedNs == _ServedTime.maxCreditNs)
        // The next round starts by itself.
        try await waitUntil(unanswered.count == 2)
        #expect(stopwatch.elapsedNs == _ServedTime.maxCreditNs)
        unanswered[1]()
    }

    /// Every place must answer.
    @Test func oneSlowPlaceHoldsTheRound() async throws {
        let unanswered = LockIsolated<[@Sendable () -> Void]>([])
        let answered = LockIsolated(0)
        let time = _ServedTime(probes: [
            { done in done(); answered.withValue { $0 += 1 } },
            { done in unanswered.withValue { $0.append(done) } },
        ])
        let stopwatch = _ServedStopwatch(time)
        try await waitUntil(answered.value == 1 && unanswered.count == 1)
        #expect(stopwatch.elapsedNs == 0)
        unanswered[0]()
        #expect(stopwatch.elapsedNs > 0)
    }

    @Test func activityRestartsTheQuietTime() async throws {
        let time = _ServedTime(probes: [{ done in done() }])
        let stopwatch = _ServedStopwatch(time)
        #expect(stopwatch.quietNs(lastActivity: 1) == 0)
        try await waitUntil(stopwatch.quietNs(lastActivity: 1) > 0)
        #expect(stopwatch.quietNs(lastActivity: 2) == 0)
    }

    /// The real probes are answered, also while the main thread is blocked: stuck is not slow,
    /// and a hang on the main thread must not stop the time that reports it.
    @Test func aBlockedMainThreadDoesNotStopTime() async throws {
        let time = _ServedTime(probes: _ServedTime.realProbes)
        let stopwatch = _ServedStopwatch(time)
        try await waitUntil(stopwatch.elapsedNs > 0)
        let release = DispatchSemaphore(value: 0), blocked = LockIsolated(false)
        defer { release.signal() }
        DispatchQueue.main.async { blocked.setValue(true); release.wait() }
        try await waitUntil(blocked.value)
        let before = stopwatch.elapsedNs
        // Not `waitUntil`, which counts in served time itself.
        for _ in 0..<600 where stopwatch.elapsedNs < before + 2 * _ServedTime.maxCreditNs {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(stopwatch.elapsedNs >= before + 2 * _ServedTime.maxCreditNs)
    }

    /// What happens in a nested scope is progress of the test around it.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func aNestedScopeIsProgress() async throws {
        let outer = _DrainTestExecutor()
        let before = outer.watchdogActivityNs
        let inner = _DrainTestExecutor(enclosing: outer)
        #expect(outer.watchdogActivityNs > before)
        await Task(executorPreference: inner) {}.value
        try await waitUntil(outer.watchdogActivityNs >= inner.watchdogActivityNs)
        let atEnd = outer.watchdogActivityNs
        inner.retire()
        #expect(outer.watchdogActivityNs > atEnd)
        let settled = outer.watchdogActivityNs
        await Task(executorPreference: inner) {}.value
        #expect(outer.watchdogActivityNs == settled, "work left behind by an ended scope is not progress")
    }
}
#endif
