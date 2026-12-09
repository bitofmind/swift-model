import Foundation

/// Extra reports a model test can turn on, to see what the test's exhaustivity settings hide.
///
/// Diagnostics never fail a test. Each report is recorded as a known issue: Xcode shows it
/// as an expected failure and `swift test` counts it among the known issues, while the test
/// still passes. Turn them on for a suite or a single test, for example while deciding how
/// strict a suite can be:
///
/// ```swift
/// @Suite(.modelTesting(exhaustivity: .off, diagnostics: .skippedAssertions))
/// struct EditorIntegrationTests { ... }
///
/// @Test(.modelTesting(diagnostics: .settleDiscards)) func refresh() async { ... }
/// ```
///
/// A nested scope adds its diagnostics to the enclosing scope's.
public struct ModelTestingDiagnostics: OptionSet, Sendable, Hashable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Reports what the categories the test's exhaustivity leaves out would have reported:
    /// with `exhaustivity: .off`, every unasserted change, event and probe call; with
    /// `.removing(.events)`, the unhandled events. Properties excluded with `@ModelExcluded`,
    /// a storage key's `excluded:` or a test-side `excluding:` are still not reported.
    public static let skippedAssertions = Self(rawValue: 1 << 0)

    /// Reports what each `settle()` discards when it resets the exhaustivity baseline: the
    /// changes, events and probe calls since the last assertion that no assertion consumed.
    /// The report is made whatever the test's exhaustivity, for the categories the settle resets.
    public static let settleDiscards = Self(rawValue: 1 << 1)

    /// Reports reads of model state, made by the test outside an `expect` predicate, that
    /// can't be relied on: a read right after a `settle()` (`settle()` is not a flush for a
    /// following `#expect`), and a read made while the model still had work running that then
    /// changed the value. Needs the per-test executor (macOS 15+, current Linux).
    public static let racyReads = Self(rawValue: 1 << 2)

    /// Every diagnostic.
    public static let all: Self = [.skippedAssertions, .settleDiscards, .racyReads]

    /// Diagnostics turned on for every test in the process with
    /// `SWIFT_MODEL_DIAGNOSTICS=skippedAssertions,settleDiscards,racyReads` (or `all`).
    static let environment: Self = {
        guard let value = ProcessInfo.processInfo.environment["SWIFT_MODEL_DIAGNOSTICS"] else { return [] }
        var result: Self = []
        for name in value.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            switch name {
            case "skippedAssertions": result.insert(.skippedAssertions)
            case "settleDiscards": result.insert(.settleDiscards)
            case "racyReads": result.insert(.racyReads)
            case "all": result.formUnion(.all)
            default: break
            }
        }
        return result
    }()

    /// `SWIFT_MODEL_DIAGNOSTICS_LOG=<path>`: also append each diagnostic as a JSON line.
    static let logPath: String? = ProcessInfo.processInfo.environment["SWIFT_MODEL_DIAGNOSTICS_LOG"]
}
