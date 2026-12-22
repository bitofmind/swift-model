#if canImport(Dispatch)
import AsyncAlgorithms
import ConcurrencyExtras
import Dependencies
import Foundation
import Testing
@_spi(ModelDriver) @testable import SwiftModel

/// EXPERIMENT: a live model, not under `.modelTesting`, on a clock that stands still.
@Suite(.serialized)
struct ModelDriverTests {
    typealias Instant = ModelTestClock.Instant
    func at(_ seconds: Double) -> Instant { Instant(offset: .seconds(seconds)) }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    func live() -> (ModelDriver<ModelTestClock>, Meeting) {
        let clock = ModelTestClock()
        let driver = ModelDriver(clock: clock)
        return (driver, driver.anchor { Meeting().withAnchor { $0.continuousClock = clock } })
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func everyStepIsSeenWithItsWorkDone() async throws {
        let (driver, model) = live()
        await model.start()
        var seen: [Int] = []
        while try await driver.step(through: at(60)) {
            try await driver.settle()
            seen.append(model.ticks)
            #expect(model.handled == model.ticks)
        }
        #expect(seen == Array(1...60))
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func advanceRunsEveryTick() async throws {
        let (driver, model) = live()
        await model.start()
        try await driver.advance(to: at(60))
        #expect(model.ticks == 60)
        #expect(model.handled == 60)
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func advanceUntilStopsAtTheMoment() async throws {
        let (driver, model) = live()
        await model.start()
        #expect(try await driver.advance(to: at(600)) { model.handled == 7 })
        #expect(driver.clock.now == at(7))
        #expect(model.ticks == 7)
    }

    /// As a button tap: written on the main actor, by code that doesn't come from the model.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func aDebouncedSaveAfterAWriteFromOutside() async throws {
        let (driver, model) = live()
        for round in 1...3 {
            await Task.detached { @MainActor in model.title = "\(round)" }.value
            let start = driver.clock.now
            try await driver.advance(to: start.advanced(by: .milliseconds(999)))
            #expect(model.saved.value.count == round - 1)
            try await driver.advance(to: start.advanced(by: .seconds(1)))
            #expect(model.saved.value == (1...round).map(String.init))
        }
    }

    /// Work the driver can't see: waited for only when it is reported as busy.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test(arguments: [false, true]) func aRequestTakingRealTime(reported: Bool) async throws {
        let (driver, model) = live()
        let network: @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(200)) }
        await Task.detached { model.load { if reported { await driver.busy { await network() } } else { await network() } } }.value
        try await driver.settle()
        #expect(model.loaded == reported)
    }

    /// Two messages arrive in either order. They are handled in the same order each time, the
    /// second when the model is done with the first.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test(arguments: [false, true]) func heldMessagesHaveAFixedOrder(reversed: Bool) async throws {
        let (driver, model) = live()
        let log = LockIsolated<[String]>([])
        let near = ["a", "b"].map(driver.link), far = ["a", "b"].map(driver.link)
        for link in near { link.sent() }
        for index in reversed ? [1, 0] : [0, 1] {
            far[index].received {
                log.withValue { $0.append("message \(index)") }
                model.load { for _ in 0..<20 { await Task.yield() }; log.withValue { $0.append("handled \(index)") } }
            }
        }
        #expect(log.value == [])
        try await driver.settle()
        #expect(log.value == ["message 0", "handled 0", "message 1", "handled 1"])
    }

    /// `settle` waits for a message on its way, for a connection being made, and for the other
    /// end to notice that one was closed.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func aLinkUnderWayIsWaitedFor() async throws {
        let (driver, _) = live()
        let group = DrivenGroup([driver])
        let log = LockIsolated<[String]>([])
        let near = driver.link("a")
        func whileSettling(_ reason: String, _ finish: () -> Void) async throws {
            let done = LockIsolated(false)
            let settle = Task { try await group.settle(); done.setValue(true) }
            while group.waitingFor == nil { await Task.yield() }
            #expect(group.waitingFor == reason)
            #expect(!done.value)
            finish()
            try await settle.value
        }
        let far = LockIsolated<DriverLink?>(nil)
        try await whileSettling("link a: it has 1 end(s), not 2") { far.setValue(driver.link("a")) }
        near.sent()
        try await whileSettling("link a: a message on its way") { far.value!.received { log.withValue { $0.append("received") } } }
        far.value!.sent()   // lost: the other end closes before it arrives
        near.close()
        near.received { log.withValue { $0.append("too late") } }
        try await whileSettling("link a: only one end has closed") { far.value!.closedByPeer { log.withValue { $0.append("closed") } } }
        #expect(log.value == ["received", "closed"])
    }

    /// Each driver has its own model, clock and queue; the group keeps the time the same.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func twoDriversStepTogether() async throws {
        let (first, a) = live(), (second, b) = live()
        let group = DrivenGroup([first, second])
        await a.start()
        try await group.advance(to: .milliseconds(500))
        await b.start()
        var seen: [[Int]] = []
        while try await group.step(through: .seconds(3)) {
            seen.append([a.ticks, a.handled, b.ticks, b.handled])
            #expect(first.clock.now == second.clock.now)
        }
        #expect(seen == [[1, 1, 0, 0], [1, 1, 1, 1], [2, 2, 1, 1], [2, 2, 2, 2], [3, 3, 2, 2]])
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func settleEndsWhenCancelled() async throws {
        let (driver, _) = live()
        let group = DrivenGroup([driver])
        let wait = Task { try await driver.busy("forever") { try await Task.sleep(for: .seconds(1000)) } }
        let settle = Task { try await group.settle() }
        while group.waitingFor == nil { await Task.yield() }
        #expect(group.waitingFor == "process 0: busy with forever")
        settle.cancel()
        await #expect(throws: CancellationError.self) { try await settle.value }
        wait.cancel()
        _ = await wait.result
    }
}

@Model struct Meeting {
    var ticks = 0
    var handled = 0
    var title = ""
    var loaded = false
    let saved = LockIsolated<[String]>([])

    func onActivate() {
        node.forEach(Observed(initial: false) { title }.debounce(for: .seconds(1), clock: AnyClockBox(node.continuousClock))) { title in
            saved.withValue { $0.append(title) }
        }
        // Follows `ticks` through an observation, a yield and the main actor.
        node.forEach(Observed(initial: false) { ticks }) { ticks in
            for _ in 0..<5 { await Task.yield() }
            await MainActor.run { handled = ticks }
        }
    }

    @MainActor func start() {
        node.task {
            while true {
                try await node.continuousClock.sleep(for: .seconds(1))
                ticks += 1
            }
        } catch: { _ in }
    }

    func load(_ request: @escaping @Sendable () async -> Void) {
        node.task { await request(); loaded = true }
    }
}

struct AnyClockBox: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by d: Duration) -> Self { .init(offset: offset + d) }
        func duration(to o: Self) -> Duration { o.offset - offset }
        static func < (l: Self, r: Self) -> Bool { l.offset < r.offset }
    }
    let _now: @Sendable () -> Duration, _sleep: @Sendable (Duration) async throws -> Void
    init<C: Clock>(_ clock: C) where C.Duration == Duration {
        let start = clock.now
        _now = { start.duration(to: clock.now) }
        _sleep = { try await clock.sleep(until: start.advanced(by: $0), tolerance: nil) }
    }
    var now: Instant { .init(offset: _now()) }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws { try await _sleep(deadline.offset) }
}
#endif
