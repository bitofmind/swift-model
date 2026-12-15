import Testing
import Clocks
import Dependencies
@testable import SwiftModel

/// A timer whose tick handler takes several executor hops before the timer sleeps again.
@Model private struct HoppingTimerModel {
    var ticks = 0

    func onActivate() {
        node.forEach(node.continuousClock.timer(interval: .seconds(1))) { _ in
            for _ in 0..<40 { await Task.yield() }
            ticks += 1
        }
    }
}

/// `TestClock.advance` resumes a sleeper, then yields through `Task.megaYield` (background-
/// priority detached tasks) before it looks for the next sleeper. If the woken model work has
/// not slept again by then, `advance` jumps to its target and the remaining ticks are lost.
@Suite(.modelTesting(exhaustivity: .off))
struct TestClockAdvanceTickTests {
    @Test(arguments: 0..<20) func advanceDeliversEveryTick(_ run: Int) async {
        let clock = TestClock()
        let model = HoppingTimerModel().withAnchor { $0.continuousClock = clock }
        await settle()
        await clock.advance(by: .seconds(6))
        await expect(model.ticks == 6)
    }
}
