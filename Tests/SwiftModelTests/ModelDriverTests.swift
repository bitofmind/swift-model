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
    @Test func everyStepIsSeenWithItsWorkDone() async {
        let (driver, model) = live()
        await model.start()
        var seen: [Int] = []
        while await driver.step(through: at(60)) {
            await driver.quiet()
            seen.append(model.ticks)
            #expect(model.handled == model.ticks)
        }
        #expect(seen == Array(1...60))
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func advanceRunsEveryTick() async {
        let (driver, model) = live()
        await model.start()
        await driver.advance(to: at(60))
        #expect(model.ticks == 60)
        #expect(model.handled == 60)
    }

    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func advanceUntilStopsAtTheMoment() async {
        let (driver, model) = live()
        await model.start()
        #expect(await driver.advance(to: at(600)) { model.handled == 7 })
        #expect(driver.clock.now == at(7))
        #expect(model.ticks == 7)
    }

    /// As a button tap: written on the main actor, by code that doesn't come from the model.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test func aDebouncedSaveAfterAWriteFromOutside() async {
        let (driver, model) = live()
        for round in 1...3 {
            await Task.detached { @MainActor in model.title = "\(round)" }.value
            let start = driver.clock.now
            await driver.advance(to: start.advanced(by: .milliseconds(999)))
            #expect(model.saved.value.count == round - 1)
            await driver.advance(to: start.advanced(by: .seconds(1)))
            #expect(model.saved.value == (1...round).map(String.init))
        }
    }

    /// Work the driver can't see: waited for only when it is reported as busy.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    @Test(arguments: [false, true]) func aRequestTakingRealTime(reported: Bool) async {
        let (driver, model) = live()
        let network: @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(200)) }
        await Task.detached { model.load { if reported { await driver.busy(network) } else { await network() } } }.value
        await driver.quiet()
        #expect(model.loaded == reported)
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
