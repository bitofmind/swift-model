import Foundation
import Testing
@testable import SwiftModel

// The audit logs to a file per test; a test turns it on for its own anchor with
// `ExhaustivityAudit.$testConfiguration`, because the process environment can't be set
// reliably from a test. Each test uses its own model types and filters the log by them.

private struct AuditLog {
    let path = NSTemporaryDirectory() + "exhaustivity-audit-\(UUID().uuidString).jsonl"

    func anchor<M: Model>(_ model: M, options: ModelOption = []) -> M {
        ExhaustivityAudit.$testConfiguration.withValue(.init(logPath: path)) {
            model.withAnchor(options: options)
        }
    }

    var lines: [[String: Any]] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        }
    }

    func findings(_ model: String, property: String? = nil) -> [[String: Any]] {
        lines.filter { $0["model"] as? String == model && (property == nil || $0["property"] as? String == property) }
    }

    func remove() { try? FileManager.default.removeItem(atPath: path) }
}

@Model private struct AuditScopeLeaf {
    var y = 0
}

@Model private struct AuditScopeChild {
    var x = 0
    var z = 0
    var leaf = AuditScopeLeaf()
}

@Model private struct AuditScopeRoot {
    var a = 0
    var b = 0
    var left = AuditScopeChild()
    var right = AuditScopeChild()
}

@Model private struct AuditOffModel {
    var shown = 0
    var hidden = 0
}

@Model private struct AuditSettleModel {
    var kept = 0
    var discarded = 0
}

@Model private struct AuditFullModel {
    var shown = 0
    var hidden = 0
}

@Model private struct AuditEpochModel {
    var fromActivate = 0
    var fromActivateTask = 0
    var fromActivateTaskOther = 0
    var beforeFirstAssert = 0
    var afterFirstAssert = 0
    var asserted = 0

    func onActivate() {
        fromActivate = 1
        node.task {
            fromActivateTask = 1
            fromActivateTaskOther = 1
        }
    }
}

@Model private struct AuditOriginChild {
    var fromActivate = 0
    var fromActivateTask = 0
    var fromActivateTaskOther = 0

    func onActivate() {
        fromActivate = 1
        node.task {
            fromActivateTask = 1
            fromActivateTaskOther = 1
        }
    }
}

@Model private struct AuditOriginParent {
    var fromActivate = 0
    var tick = 0
    var fromTest = 0
    var child: AuditOriginChild?
    var trigger = 0

    func onActivate() {
        fromActivate = 1
        node.forEach(Observed(initial: false) { trigger }) { _ in
            tick += 1
        }
    }
}

@Model private struct AuditEqualModel {
    var flag = false
    var other = 0
}

@Model private struct AuditChild {
    var count = 0
}

@Model private struct AuditParent {
    var child = AuditChild()
    var top = 0
}

@Suite(.modelTesting(exhaustivity: .off))
struct ExhaustivityAuditTests {
    @Test func logsFindingInAnOffSuite() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditOffModel())
        model.shown = 1
        model.hidden = 1
        await expect { model.shown == 1 }

        let hidden = log.findings("AuditOffModel", property: "hidden")
        #expect(hidden.count == 1)
        let line = hidden.first ?? [:]
        #expect(line["category"] as? String == "state")
        #expect(line["site"] as? String == "after_expect")
        #expect(line["configured"] as? Bool == false)
        #expect(line["dependency"] as? Bool == false)
        #expect(line["depth"] as? Int == 0)
        #expect(line["equal"] as? Bool == false)
        #expect(line["suite"] as? String == "ExhaustivityAuditTests")
        #expect((line["test"] as? String)?.hasSuffix("logsFindingInAnOffSuite()") == true)
        #expect(line["change"] as? String == "0 → 1")
        // The asserted property is not a finding.
        #expect(log.findings("AuditOffModel", property: "shown").isEmpty)
    }

    @Test func logsSettleDiscard() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditSettleModel())
        model.kept = 1
        model.discarded = 1
        await settle { model.kept == 1 }

        let discarded = log.findings("AuditSettleModel", property: "discarded")
        #expect(discarded.count == 1)
        #expect(discarded.first?["site"] as? String == "settle_discard")
        #expect(discarded.first?["configured"] as? Bool == false)
        #expect(log.findings("AuditSettleModel", property: "kept").isEmpty)
    }

    @Test func classifiesEpochs() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditEpochModel())
        model.beforeFirstAssert = 1
        // Waiting for the activation task discards the other activation writes.
        await settle { model.fromActivateTask == 1 }
        model.afterFirstAssert = 1
        model.asserted = 1
        await expect { model.asserted == 1 }

        func epoch(_ property: String) -> String? {
            log.findings("AuditEpochModel", property: property).first?["epoch"] as? String
        }
        #expect(epoch("fromActivate") == "activation")
        #expect(epoch("fromActivateTaskOther") == "activation")
        #expect(epoch("beforeFirstAssert") == "pre_assert")
        #expect(epoch("afterFirstAssert") == "test")
        #expect(log.findings("AuditEpochModel", property: "fromActivateTask").isEmpty)
    }

    @Test func recordsActivationOrigin() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditOriginParent())
        await settle()

        // An observer started in the root's activation keeps its origin after the first
        // assertion, though its epoch is then `test`.
        model.trigger = 1
        await expect { model.trigger == 1 && model.tick == 1 }
        model.trigger = 2
        model.fromTest = 1
        await expect { model.trigger == 2 && model.fromTest == 1 }

        // A model the test adds is activated in the test's own task; its activation and the
        // tasks it starts are attributed to it.
        model.child = AuditOriginChild()
        await settle { model.child?.fromActivateTask == 1 }

        func line(_ model: String, _ property: String) -> [String: Any] {
            log.findings(model, property: property).first ?? [:]
        }
        let rootActivate = line("AuditOriginParent", "fromActivate")
        #expect(rootActivate["origin"] as? String == "root_activation")
        #expect(rootActivate["activated"] as? String == "AuditOriginParent")
        #expect(rootActivate["epoch"] as? String == "activation")

        let tick = line("AuditOriginParent", "tick")
        #expect(tick["origin"] as? String == "root_activation")
        #expect(tick["epoch"] as? String == "test")

        let fromTest = line("AuditOriginParent", "fromTest")
        #expect(fromTest.isEmpty)
        let trigger = log.findings("AuditOriginParent", property: "trigger")
        #expect(trigger.isEmpty)

        let childActivate = line("AuditOriginChild", "fromActivate")
        #expect(childActivate["origin"] as? String == "added_activation")
        #expect(childActivate["activated"] as? String == "AuditOriginChild")
        #expect(childActivate["epoch"] as? String == "test")
        #expect(line("AuditOriginChild", "fromActivateTaskOther")["origin"] as? String == "added_activation")
    }

    @Test func recordsScopeRelativeToAssertedModels() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditScopeRoot())
        model.b = 1
        await settle()

        model.left.x = 1
        model.left.z = 1
        model.left.leaf.y = 1
        model.right.x = 1
        model.a = 1
        // Reads `model.left` only to navigate: the root is not asserted on, `left` is.
        await expect { model.left.x == 1 }

        func scope(_ model: String, _ property: String) -> String? {
            log.findings(model, property: property).first?["scope"] as? String
        }
        #expect(scope("AuditScopeRoot", "b") == "none_asserted")
        #expect(scope("AuditScopeChild", "z") == "asserted")
        #expect(scope("AuditScopeLeaf", "y") == "below_asserted")
        #expect(scope("AuditScopeRoot", "a") == "outside")
        #expect(log.findings("AuditScopeChild", property: "x").map { $0["scope"] as? String } == ["outside"])

        // The finding's own context comes first in its lineage, the root last.
        // `[Any]`: Linux's JSONSerialization may not bridge large identifiers to `Int`.
        let leafLineage = log.findings("AuditScopeLeaf", property: "y").first?["lineage"] as? [Any] ?? []
        #expect(leafLineage.count == 3)
    }

    @Test func recordsAssertedContextsAtEndOfTest() async {
        let log = AuditLog()
        defer { log.remove() }
        let tester = ExhaustivityAudit.$testConfiguration.withValue(.init(logPath: log.path)) {
            ModelTester(AuditScopeRoot(), exhaustivity: .off)
        }
        let model = tester.model
        model.left.x = 1
        model.right.leaf.y = 1
        let here = FileAndLine(fileID: #fileID, filePath: #filePath, line: #line, column: #column)
        await tester.access.expect(
            settleResetting: nil, at: here,
            predicates: [.init(predicate: { model.left.x == 1 && model.right.leaf.y == 1 }, fileAndLine: here)]
        )
        tester.access.checkExhaustion(at: tester.fileAndLine, includeUpdates: false, checkTasks: true)
        tester.cleanupHandledExternally = true

        let asserted = log.lines.filter { $0["kind"] as? String == "asserted" }
        #expect(asserted.count == 1)
        #expect((asserted.first?["contexts"] as? [Any])?.count == 2)
    }

    @Test func testWritesHaveNoOrigin() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditOffModel())
        model.shown = 1
        model.hidden = 1
        await expect { model.shown == 1 }

        let hidden = log.findings("AuditOffModel", property: "hidden").first ?? [:]
        #expect(hidden["origin"] is NSNull)
        #expect(hidden["activated"] is NSNull)
    }

    @Test func recordsEqualValueAndDepth() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditParent())
        await settle { model.top == 0 }
        model.child.count = 1
        model.child.count = 0
        model.top = 1
        await expect { model.top == 1 }

        let line = log.findings("AuditChild", property: "count").first ?? [:]
        #expect(line["equal"] as? Bool == true)
        #expect(line["depth"] as? Int == 1)
        #expect(line["path"] as? String == "AuditParent>AuditChild.count")
        // Both writes are findings; identical lines of one test are logged once.
        #expect(log.findings("AuditChild", property: "count").count == 2)
    }

    @Test func dedupesIdenticalFindings() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditEqualModel())
        await settle { model.other == 0 }
        for _ in 0..<3 {
            model.flag = true
            model.flag = false
            model.other += 1
            await expect { model.other > 0 }
        }
        // `flag` goes false -> true -> false each round: two distinct lines, however often.
        #expect(log.findings("AuditEqualModel", property: "flag").count == 2)
    }

    @Test func logsEndOfTestFinding() async {
        let log = AuditLog()
        defer { log.remove() }
        let tester = ExhaustivityAudit.$testConfiguration.withValue(.init(logPath: log.path)) {
            ModelTester(AuditOffModel(), exhaustivity: .off)
        }
        tester.model.hidden = 1
        tester.access.checkExhaustion(at: tester.fileAndLine, includeUpdates: false, checkTasks: true)
        tester.cleanupHandledExternally = true

        let hidden = log.findings("AuditOffModel", property: "hidden")
        #expect(hidden.count == 1)
        #expect(hidden.first?["site"] as? String == "end_of_test")
        #expect(hidden.first?["epoch"] as? String == "pre_assert")
    }

    @Test func offDoesNotLogWithoutConfiguration() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = AuditOffModel().withAnchor()
        model.hidden = 1
        model.shown = 1
        await expect { model.shown == 1 }
        #expect(log.lines.isEmpty)
    }
}

/// Test outcomes are unchanged: the configured exhaustivity still reports what it reported.
@Suite(.modelTesting)
struct ExhaustivityAuditOutcomeTests {
    @Test func configuredFailureStillReportedAndMarked() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditFullModel())
        model.shown = 1
        model.hidden = 1
        await withKnownIssue {
            await expect { model.shown == 1 }
        }
        let hidden = log.findings("AuditFullModel", property: "hidden")
        #expect(hidden.count == 1)
        #expect(hidden.first?["configured"] as? Bool == true)
    }

    @Test func fullyAssertedTestAddsNoIssue() async {
        let log = AuditLog()
        defer { log.remove() }
        let model = log.anchor(AuditFullModel())
        model.shown = 1
        await expect { model.shown == 1 }
        #expect(log.findings("AuditFullModel").isEmpty)
    }
}
