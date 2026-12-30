import ConcurrencyExtras
import Foundation
import IssueReporting
import Testing
@testable import SwiftModel

/// A failed `expect(condition)` or `settle(condition)` is reported where the test calls it,
/// not inside the library.
@Suite struct ExpectFailureLocationTests {
    @Test func expectWithAnEqualityReportsTheCaller() async {
        let locations = await failureLocations { model in
            await expect(model.count == 1); return #line
        }
        #expect(locations.reported == [locations.expected])
    }

    @Test func expectWithABoolReportsTheCaller() async {
        let locations = await failureLocations { model in
            await expect(model.isOn); return #line
        }
        #expect(locations.reported == [locations.expected])
    }

    @Test func settleWithAnEqualityReportsTheCaller() async {
        let locations = await failureLocations { model in
            await settle(model.count == 1); return #line
        }
        #expect(locations.reported == [locations.expected])
    }

    @Test func settleWithABoolReportsTheCaller() async {
        let locations = await failureLocations { model in
            await settle(model.isOn); return #line
        }
        #expect(locations.reported == [locations.expected])
    }

    /// A helper can pass on its caller's location.
    @Test func aPassedLineIsReported() async {
        let locations = await failureLocations { model in
            await expect(model.count == 1, line: 4711)
            return 4711
        }
        #expect(locations.reported == [locations.expected])
    }

    /// In a block, each failure is reported at its own condition.
    @Test func aBlockReportsTheFailingCondition() async {
        let locations = await failureLocations { model in
            await expect {
                model.count == 0
                model.isOn
            }
            return #line - 2
        }
        #expect(locations.reported == [locations.expected])
    }

    private func failureLocations(
        _ body: @Sendable (LocationModel) async -> UInt
    ) async -> (reported: [String], expected: String) {
        let reporter = LocationReporter()
        let line = LockIsolated<UInt>(0)
        await withIssueReporters([reporter]) {
            await TestAccessOverrides.$expectGraceNanoseconds.withValue(50_000_000) {
                await withModelTesting(exhaustivity: .off) {
                    let called = await body(LocationModel().withAnchor())
                    line.setValue(called)
                }
            }
        }
        return (reporter.locations.value, "\(#fileID):\(line.value)")
    }
}

@Model private struct LocationModel {
    var count = 0
    var isOn = false
}

private struct LocationReporter: IssueReporter {
    let locations = LockIsolated<[String]>([])

    func reportIssue(_ message: @autoclosure () -> String?, severity: IssueSeverity, fileID: StaticString, filePath: StaticString, line: UInt, column: UInt) {
        locations.withValue { $0.append("\(fileID):\(line)") }
    }
}
