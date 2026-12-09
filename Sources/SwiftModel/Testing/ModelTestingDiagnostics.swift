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

    /// Every diagnostic.
    public static let all: Self = [.skippedAssertions, .settleDiscards]
}
