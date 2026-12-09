import Foundation
import Testing
@testable import SwiftModel

/// Collects the diagnostics a scope records as known issues. Real failures still fail the test.
private final class DiagnosticsReporter: @unchecked Sendable {
    private let lock = NSLock()
    private var _known: [String] = []
    var known: [String] { lock.withLock { _known } }
    func record(_ message: String) { lock.withLock { _known.append(message) } }
}

@Model private struct DiagnosticsModel {
    var asserted = 0
    var unasserted = 0
    var discarded = 0
}

/// Runs `body` in its own model-testing scope (so the end-of-scope check is captured too)
/// and returns what was reported.
private func report(
    exhaustivity: Exhaustivity = .full,
    diagnostics: ModelTestingDiagnostics,
    _ body: @escaping @Sendable () async -> Void
) async -> DiagnosticsReporter {
    let reporter = DiagnosticsReporter()
    await _KnownIssueObserver.$current.withValue({ reporter.record($0) }) {
        await withModelTesting(exhaustivity: exhaustivity, diagnostics: diagnostics) {
            await body()
        }
    }
    return reporter
}

struct ModelTestingDiagnosticsTests {
    @Test func skippedAssertionsReportsWhatOffHides() async {
        let reporter = await report(exhaustivity: .off, diagnostics: .skippedAssertions) {
            let model = DiagnosticsModel().withAnchor()
            model.asserted = 1
            model.unasserted = 1
            await expect { model.asserted == 1 }
        }
        #expect(reporter.known.contains { $0.contains("unasserted") })
        #expect(!reporter.known.contains { $0.contains("DiagnosticsModel.asserted:") })
    }

    @Test func offWithoutDiagnosticsReportsNothing() async {
        let reporter = await report(exhaustivity: .off, diagnostics: []) {
            let model = DiagnosticsModel().withAnchor()
            model.unasserted = 1
            await expect { model.asserted == 0 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func settleDiscardsReportsWhatTheResetDrops() async {
        let reporter = await report(diagnostics: .settleDiscards) {
            let model = DiagnosticsModel().withAnchor()
            model.discarded = 1
            await settle()
            model.asserted = 1
            await expect { model.asserted == 1 }
        }
        let discards = reporter.known.filter { $0.contains("settle() discarded") }
        #expect(discards.count == 1)
        #expect(discards.first?.contains("DiagnosticsModel.discarded: 0 → 1") == true)
        #expect(discards.first?.contains("DiagnosticsModel.asserted:") == false)
    }

    @Test func settleDiscardsSkipsWhatThePredicateAsserted() async {
        let reporter = await report(diagnostics: .settleDiscards) {
            let model = DiagnosticsModel().withAnchor()
            model.asserted = 1
            model.discarded = 1
            await settle { model.asserted == 1 }
        }
        let discards = reporter.known.filter { $0.contains("settle() discarded") }
        #expect(discards.count == 1)
        #expect(discards.first?.contains("DiagnosticsModel.discarded: 0 → 1") == true)
        #expect(discards.first?.contains("DiagnosticsModel.asserted:") == false)
    }

    @Test func settleDiscardsReportsEvenWhenExhaustivityIsOff() async {
        let reporter = await report(exhaustivity: .off, diagnostics: .settleDiscards) {
            let model = DiagnosticsModel().withAnchor()
            model.discarded = 1
            await settle()
        }
        #expect(reporter.known.contains { $0.contains("settle() discarded") && $0.contains("discarded") })
    }

    @Test func settleWithNothingToDiscardReportsNothing() async {
        let reporter = await report(diagnostics: .settleDiscards) {
            let model = DiagnosticsModel().withAnchor()
            await settle()
            model.asserted = 1
            await expect { model.asserted == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func nestedScopesAddDiagnostics() async {
        let reporter = DiagnosticsReporter()
        await _KnownIssueObserver.$current.withValue({ reporter.record($0) }) {
            await withModelTesting(diagnostics: .settleDiscards) {
                await withModelTesting(exhaustivity: .off, diagnostics: .skippedAssertions) {
                    let model = DiagnosticsModel().withAnchor()
                    model.discarded = 1
                    await settle()
                    model.unasserted = 1
                    await expect { model.asserted == 0 }
                }
            }
        }
        #expect(reporter.known.contains { $0.contains("settle() discarded") })
        #expect(reporter.known.contains { $0.contains("unasserted") && !$0.contains("settle() discarded") })
    }

    @Test func fullExhaustivityStillFailsWithDiagnosticsOn() async {
        await withKnownIssue {
            _ = await report(diagnostics: .all) {
                let model = DiagnosticsModel().withAnchor()
                model.unasserted = 1
                model.asserted = 1
                await expect { model.asserted == 1 }
            }
        } matching: { issue in
            issue.description.contains("unasserted")
        }
    }
}
