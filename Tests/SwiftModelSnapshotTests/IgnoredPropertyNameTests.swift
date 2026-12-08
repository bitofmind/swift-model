#if !os(Android)
import Testing
@testable import SwiftModel
import IssueReporting

private final class IgnoredNameBox: @unchecked Sendable { var value = 0 }

@Model
private struct ModelWithIgnoredProperties {
    var first = 0
    @_ModelIgnored let box = IgnoredNameBox()
    var second = 0
    @_ModelIgnored var scratch = 0
    var third = 0
}

/// A property declared after an `@_ModelIgnored` stored property is named correctly in
/// exhaustivity failures. The custom mirror lists ignored properties but `visit(with:)` skips
/// them, so a lookup by visit index used to report each later property under its predecessor's
/// name (`box: 0 → 7` for a write to `second`).
@Suite(.modelTesting(exhaustivity: .off))
struct IgnoredPropertyNameTests {
    @Test func propertiesAfterIgnoredOnesAreNamedCorrectly() async {
        let reporter = CapturingIssueReporter()
        await withIssueReporters([reporter]) {
            await withModelTesting(exhaustivity: .state) {
                let model = ModelWithIgnoredProperties().withAnchor()
                model.second = 7
                model.third = 9
                model.first = 1
                await expect { model.first == 1 }
            }
        }
        let message = reporter.messages.joined(separator: "\n")
        #expect(message.contains("second: 0 → 7"))
        #expect(message.contains("third: 0 → 9"))
        #expect(!message.contains("box"))
        #expect(!message.contains("scratch"))
    }

    @Test func visitedNamesSkipIgnoredProperties() {
        #expect(ModelWithIgnoredProperties._visitedPropertyNames == ["first", "second", "third"])
    }
}
#endif
