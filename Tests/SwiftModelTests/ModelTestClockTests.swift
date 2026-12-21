import Testing
import Foundation
import Clocks
import ConcurrencyExtras
import Dependencies
@testable import SwiftModel

private func blockThread() { Thread.sleep(forTimeInterval: 0.15) }
@MainActor private func keepMainThreadBusy() async {
    for _ in 0..<6 {
        blockThread()
        await Task.yield()
    }
}
@MainActor private func visitMainActor() async { await Task.yield() }

@Model private struct TickModel {
    enum Kind: CaseIterable { case plain, hopping, mainActor, visitsMainActor }
    let kind: Kind
    var ticks = 0

    func onActivate() {
        let clock = node.continuousClock
        switch kind {
        case .plain:
            node.forEach(clock.timer(interval: .seconds(1))) { _ in ticks += 1 }
        case .hopping:
            node.forEach(clock.timer(interval: .seconds(1))) { _ in
                for _ in 0..<40 { await Task.yield() }
                ticks += 1
            }
        case .mainActor:
            node.task { @MainActor in
                while true {
                    try await clock.sleep(for: .seconds(1))
                    await Task.yield()
                    ticks += 1
                }
            } catch: { _ in }
        case .visitsMainActor:
            node.task {
                while true {
                    try await clock.sleep(for: .seconds(1))
                    await visitMainActor()
                    ticks += 1
                }
            } catch: { _ in }
        }
    }
}

/// A slow main-actor timer next to a fast ordinary one: the ordinary one must not run ahead.
@Model private struct MixedModel {
    let clock: ModelTestClock
    let log: LockIsolated<[String]>

    func onActivate() {
        node.task { @MainActor in
            while true {
                try await clock.sleep(for: .seconds(1))
                for _ in 0..<5 { await Task.yield() }
                log.withValue { [now = clock.now.offset] in $0.append("main \(now)") }
            }
        } catch: { _ in }
        node.task {
            while true {
                try await clock.sleep(for: .milliseconds(1500))
                log.withValue { [now = clock.now.offset] in $0.append("other \(now)") }
            }
        } catch: { _ in }
    }
}

@Model private struct DebounceModel {
    var text = ""
    var committed: [String] = []

    func onActivate() {
        node.forEach(Observed(initial: false) { text }, cancelPrevious: true) { text in
            guard (try? await node.continuousClock.sleep(for: .milliseconds(300))) != nil else { return }
            committed.append(text)
        }
    }
}

@Suite(.modelTesting(exhaustivity: .off))
struct ModelTestClockTests {
    @Test(arguments: TickModel.Kind.allCases.flatMap { kind in (0..<10).map { (kind, $0) } })
    private func everyTickArrives(_ kind: TickModel.Kind, _ run: Int) async {
        let clock = ModelTestClock()
        let model = TickModel(kind: kind).withAnchor { $0.continuousClock = clock }
        await clock.advance(by: .seconds(20))
        #expect(model.ticks == 20)
        await clock.advance(by: .milliseconds(999))
        #expect(model.ticks == 20)
        await clock.advance(by: .milliseconds(1))
        #expect(model.ticks == 21)
    }

    /// Both are due at 3 s. "other" fell asleep first (at 1.5 s, against 2 s), so it wakes first.
    @Test(arguments: 0..<10) func timersKeepTheirOrder(_ run: Int) async {
        let clock = ModelTestClock()
        let log = LockIsolated<[String]>([])
        let model = MixedModel(clock: clock, log: log).withAnchor()
        await clock.advance(by: .milliseconds(4600))
        #expect(log.value == ["main 1.0 seconds", "other 1.5 seconds", "main 2.0 seconds", "other 3.0 seconds", "main 3.0 seconds", "main 4.0 seconds", "other 4.5 seconds"])
        _ = model
    }

    /// A main thread that is busy for longer than any grace period must not cost a tick.
    @Test func aBusyMainThreadLosesNoTicks() async {
        let clock = ModelTestClock()
        let model = TickModel(kind: .mainActor).withAnchor { $0.continuousClock = clock }
        async let busy: Void = keepMainThreadBusy()
        await clock.advance(by: .seconds(2))
        #expect(model.ticks == 2)
        await busy
    }

    @Test func aDebounceCommitsOnlyTheLastValue() async {
        let clock = ModelTestClock()
        let model = DebounceModel().withAnchor { $0.continuousClock = clock }
        await clock.advance(by: .zero)
        model.text = "a"
        await clock.advance(by: .milliseconds(299))
        model.text = "ab"
        await clock.advance(by: .milliseconds(299))
        #expect(model.committed == [])
        await clock.advance(by: .milliseconds(1))
        #expect(model.committed == ["ab"])
    }

    /// Unlike `settle()`, advancing doesn't clear what the test hasn't asserted.
    @Test func advanceKeepsUnassertedChanges() async {
        await withKnownIssue {
            await withModelTesting(exhaustivity: .full) {
                let clock = ModelTestClock()
                let model = TickModel(kind: .plain).withAnchor { $0.continuousClock = clock }
                await clock.advance(by: .seconds(1))
                _ = model
            }
        } matching: { "\($0)".contains("ticks") }
    }
}

struct ModelTestClockWithoutAModelTests {
    /// Without a model test nothing says when the woken task is done, so which time it reads
    /// is not promised, only that it wakes.
    @Test func advanceWakesPlainTasks() async throws {
        let clock = ModelTestClock()
        let task = Task { try await clock.sleep(for: .seconds(1)) }
        while clock.nextDeadline == nil { await Task.yield() }
        await clock.advance(by: .seconds(5))
        try await task.value
        #expect(clock.now.offset == .seconds(5))
    }

    @Test func aCancelledSleepIsRemoved() async {
        let clock = ModelTestClock()
        let task = Task { try await clock.sleep(for: .seconds(1)) }
        while clock.nextDeadline == nil { await Task.yield() }
        task.cancel()
        _ = await task.result
        #expect(clock.nextDeadline == nil)
    }
}
