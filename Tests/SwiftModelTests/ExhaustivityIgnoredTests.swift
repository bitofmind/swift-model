import Foundation
import Testing
@testable import SwiftModel

// `@ExhaustivityIgnored`: tracked as usual, but unasserted writes are never reported.

@Model private struct IgnoredModel {
    var count = 0
    @ExhaustivityIgnored var log: [String] = []
    @ExhaustivityIgnored var generation = 0

    func onActivate() {
        log.append("activated")
        generation += 1
    }

    func increment() {
        count += 1
        log.append("increment")
        generation += 1
    }

    func onlyBookkeeping() {
        log.append("bookkeeping")
    }

    func bookkeepingAndSibling() {
        log.append("both")
        count += 1
    }
}

@Model private struct IgnoredObservedModel {
    @ExhaustivityIgnored var ticks = 0
    var seen = 0

    func onActivate() {
        node.forEach(Observed { ticks }) { value in
            seen = value
        }
    }
}

@Suite(.modelTesting)
struct ExhaustivityIgnoredTests {
    @Test func unassertedWritesInActivateAndActionAreNotReported() async {
        let model = IgnoredModel().withAnchor()
        model.increment()
        model.onlyBookkeeping()
        await expect(model.count == 1)
    }

    @Test func expectOnIgnoredPropertyStillWorks() async {
        let model = IgnoredModel().withAnchor()
        model.onlyBookkeeping()
        await expect(model.log == ["activated", "bookkeeping"])
        await expect(model.generation == 1)
    }

    @Test func nonIgnoredSiblingIsStillReported() async {
        await withKnownIssue {
            let model = IgnoredModel().withAnchor()
            model.bookkeepingAndSibling()
            await expect(model.log.count == 2)
        }
    }

    @Test func ignoredPropertyStaysObserved() async {
        let model = IgnoredObservedModel().withAnchor()
        model.ticks = 3
        await expect(model.seen == 3)
    }
}

@Suite(.modelTesting(.adding(.transitions)))
struct ExhaustivityIgnoredTransitionsTests {
    @Test func ignoredWritesAreNotRequiredUnderTransitions() async {
        let model = IgnoredModel().withAnchor()
        model.increment()
        model.increment()
        await expect(model.count == 1)
        await expect(model.count == 2)
    }

    @Test func siblingTransitionsAreStillRequired() async {
        await withKnownIssue {
            let model = IgnoredModel().withAnchor()
            model.increment()
            model.increment()
            await expect(model.count == 2)
        }
    }
}

@Model private struct IgnoredAuditModel {
    var shown = 0
    @ExhaustivityIgnored var hidden = 0
}

@Suite(.modelTesting(exhaustivity: .off))
struct ExhaustivityIgnoredAuditTests {
    @Test func auditLogsIgnoredWritesFlagged() async {
        let path = NSTemporaryDirectory() + "exhaustivity-ignored-\(UUID().uuidString).jsonl"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let model = ExhaustivityAudit.$testConfiguration.withValue(.init(logPath: path)) {
            IgnoredAuditModel().withAnchor()
        }
        model.shown = 1
        model.hidden = 1
        await settle { model.shown == 1 }

        let lines: [[String: Any]] = (try? String(contentsOfFile: path, encoding: .utf8))?
            .split(separator: "\n")
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] } ?? []
        let hidden = lines.filter { $0["model"] as? String == "IgnoredAuditModel" && $0["property"] as? String == "hidden" }
        #expect(hidden.count == 1)
        #expect(hidden.first?["ignored"] as? Bool == true)
        #expect(hidden.first?["change"] as? String == "0 → 1")
        // Not-ignored findings carry the flag too, as false.
        let shown = lines.filter { $0["model"] as? String == "IgnoredAuditModel" && $0["property"] as? String == "shown" }
        #expect(shown.allSatisfy { $0["ignored"] as? Bool == false })
    }
}
