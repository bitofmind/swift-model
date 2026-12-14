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

    /// Reports a read of model state, made by the test outside an `expect` predicate, while
    /// the model still had work running that then changed the value: the test read a value
    /// that was about to change, so it passes or fails by timing. On by default.
    ///
    /// A read counts as the test's whatever path it takes (a property, a computed property,
    /// a model method), except reads by a call that also writes the model (an action such as
    /// `model.tapped()` deciding what to do) and by model code that runs on the test's task
    /// (`onActivate`, an awaited model method). Needs the per-test executor and symbol lookup
    /// (macOS 15+ and the other Apple platforms' matching releases); elsewhere nothing is
    /// reported.
    public static let racyReads = Self(rawValue: 1 << 2)

    /// Reports a read of model state, made by the test outside an `expect` predicate, right
    /// after a `settle()` in the test body. The model is quiet then, so the value is stable:
    /// this is a style check that the assertion belongs in `expect`, which also counts the
    /// read for exhaustivity. A `settle()` in a helper the test calls is not one. Off by
    /// default; same platform needs as ``racyReads``.
    public static let readsAfterSettle = Self(rawValue: 1 << 3)

    /// Every diagnostic.
    public static let all: Self = [.skippedAssertions, .settleDiscards, .racyReads, .readsAfterSettle]

    /// The diagnostics every model test has unless the environment says otherwise.
    public static let defaults: Self = [.racyReads]

    /// The diagnostics every test in the process starts with: ``defaults``, changed by
    /// `SWIFT_MODEL_DIAGNOSTICS`, a comma-separated list applied in order. A name adds that
    /// diagnostic (`settleDiscards`, `all`), `-name` removes it (`-racyReads`), and `none`
    /// removes them all, so `none,skippedAssertions` turns on only that one.
    static let environment: Self = parse(ProcessInfo.processInfo.environment["SWIFT_MODEL_DIAGNOSTICS"])

    static func parse(_ value: String?) -> Self {
        var result = defaults
        guard let value else { return result }
        for token in value.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            let removing = token.hasPrefix("-")
            let name = removing ? String(token.dropFirst()) : token
            let option: Self
            switch name {
            case "skippedAssertions": option = .skippedAssertions
            case "settleDiscards": option = .settleDiscards
            case "racyReads": option = .racyReads
            case "readsAfterSettle": option = .readsAfterSettle
            case "all": option = .all
            case "none": result = []; continue
            default: continue
            }
            if removing { result.subtract(option) } else { result.formUnion(option) }
        }
        return result
    }

    /// `SWIFT_MODEL_DIAGNOSTICS_LOG=<path>`: also append each diagnostic as a JSON line.
    static let logPath: String? = ProcessInfo.processInfo.environment["SWIFT_MODEL_DIAGNOSTICS_LOG"]
}
