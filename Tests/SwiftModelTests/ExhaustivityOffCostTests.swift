import Foundation
import Testing
import SwiftModel

// With exhaustivity `.off` nothing the exhaustion check finds is shown, so a passing
// `expect` must not pay for it: no deep diff of the model tree and no comparison of the
// written values. Those scale with the model and the writes and ran on every `expect`,
// which turned large `.off` integration tests into timeouts.

/// Counts how often the exhaustion machinery reflects (`customDump`s) a value.
private final class ReflectionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.withLock { _count } }
    func increment() { lock.withLock { _count += 1 } }
}

private struct Counted: CustomReflectable, Sendable {   // deliberately not Equatable
    let counter: ReflectionCounter
    var n: Int

    var customMirror: Mirror {
        counter.increment()
        return Mirror(self, children: ["n": n])
    }
}

@Model private struct OffCostModel {
    var value: Counted
    var other = 0
}

struct ExhaustivityOffCostTests {
    @Test(.modelTesting(exhaustivity: .off))
    func offSkipsTheExhaustionDiffs() async {
        let counter = ReflectionCounter()
        let model = OffCostModel(value: Counted(counter: counter, n: 0)).withAnchor()
        await settle()
        model.value = Counted(counter: counter, n: 1)
        model.other = 1
        let before = counter.count
        await expect(model.other == 1)
        #expect(counter.count == before)
    }

    // Control: the same test, with exhaustivity on, does compare the written value, so the
    // counter above would have caught the work.
    @Test(.modelTesting)
    func fullComparesTheWrittenValues() async {
        let counter = ReflectionCounter()
        let model = OffCostModel(value: Counted(counter: counter, n: 0)).withAnchor()
        await settle()
        model.value = Counted(counter: counter, n: 1)
        model.value = Counted(counter: counter, n: 0)   // net unchanged: not reported
        model.other = 1
        let before = counter.count
        await expect(model.other == 1)
        #expect(counter.count > before)
    }
}
