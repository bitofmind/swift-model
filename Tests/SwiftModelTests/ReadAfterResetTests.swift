import Testing
@testable import SwiftModel
import ConcurrencyExtras

// A removed model reads its last state; in an app, `lastSeenTimeToLive` after the removal
// its state is reset to the one it was anchored with (`LastSeenReleaseQueue`). A read
// after that reset is reported. Test scopes reset at their end instead and never report,
// so these tests apply the app's reset by hand, the way the release queue does.
@Suite(.modelTesting(exhaustivity: .off))
struct ReadAfterResetTests {
    @Test func aReadAfterTheTimedResetIsReportedOncePerProperty() async {
        let list = RarList(rows: [RarRow(title: "anchored")]).withAnchor()
        let row = list.rows[0]
        row.title = "last"
        list.rows = []

        // Removed, not yet reset: the last value, nothing reported.
        #expect(row.title == "last")

        resetAfterTimeToLive(row)

        withKnownIssue {
            #expect(row.title == "anchored")
        } matching: { issue in
            issue.description.contains("Reading a removed `RarRow` model (`title`)")
                && issue.description.contains("after its removal")
        }
        // Once per model type and property.
        #expect(row.title == "anchored")
    }

    @Test func aTestScopeResetIsNotReported() async {
        let removed = LockIsolated<RarOther?>(nil)
        await withModelTesting(exhaustivity: .off) {
            let list = RarOtherList(rows: [RarOther(count: 1)]).withAnchor()
            let row = list.rows[0]
            row.count = 2
            list.rows = []
            removed.setValue(row)
        }
        // The scope's end reset it: the initial value, silently.
        #expect(removed.value?.count == 1)
    }

    private func resetAfterTimeToLive(_ model: RarRow) {
        let reference = model.modelContext._source.reference
        _ = reference.clear(ifGeneration: reference.generation, removedAt: LastSeenReleaseQueue.monotonicNanoseconds())
    }
}

@Model private struct RarRow {
    var title: String
}

@Model private struct RarList {
    var rows: [RarRow]
}

@Model private struct RarOther {
    var count: Int
}

@Model private struct RarOtherList {
    var rows: [RarOther]
}
