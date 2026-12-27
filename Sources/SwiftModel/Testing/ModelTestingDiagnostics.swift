import Foundation
#if canImport(Testing) && compiler(>=6) && !os(Android)
import Testing
#endif

/// Extra reports a model test can turn on, to see what the test's settings hide and to catch
/// reads that race the model.
///
/// ``racyReads``, on by default, fails the test: a test it reports passes or fails by timing.
/// The others never do. Each of their reports is recorded as a warning: Xcode and `swift test`
/// show it, apart from failures and known issues, while the test still passes. Under XCTest,
/// which has no warnings, it is recorded as a known issue (an expected failure).
///
/// | Diagnostic | Default | Reports |
/// |---|---|---|
/// | ``skippedAssertions`` | off | what the categories the exhaustivity leaves out would have reported |
/// | ``settleDiscards`` | off | what each `settle()` discards when it resets the baseline |
/// | ``racyReads`` | **on** | as a failure: a read outside `expect` that model work in flight then changed |
/// | ``readsAfterSettle`` | off | a read outside `expect` right after a `settle()` in the test body |
/// | ``exhaustivityAudit`` | off | measures what `.full` exhaustivity would report, as a log, never as issues |
///
/// A scope changes the diagnostics of the scope it is nested in (the defaults, at the top):
/// naming a diagnostic adds it, ``removing(_:)`` takes one away, and ``off`` turns them all
/// off.
///
/// ```swift
/// @Suite(.modelTesting(exhaustivity: .off, diagnostics: .skippedAssertions))
/// struct EditorIntegrationTests { ... }
///
/// @Test(.modelTesting(diagnostics: .removing(.racyReads))) func pollsWhileWriting() async { ... }
///
/// @Test(.modelTesting(diagnostics: [.settleDiscards, .readsAfterSettle])) func refresh() async { ... }
/// ```
///
/// `SWIFT_MODEL_DIAGNOSTICS` changes the defaults for every test in the process: a
/// comma-separated list applied in order, where a name adds a diagnostic (`settleDiscards`,
/// `all`), `-name` removes one (`-racyReads`) and `none` removes them all.
/// `SWIFT_MODEL_DIAGNOSTICS_LOG=<path>` also appends every finding to a file as a JSON line.
public struct ModelTestingDiagnostics: Sendable, ExpressibleByArrayLiteral {
    let transform: @Sendable (_DiagnosticBits) -> _DiagnosticBits

    init(_ transform: @escaping @Sendable (_DiagnosticBits) -> _DiagnosticBits) {
        self.transform = transform
    }

    /// The enclosing scope's diagnostics with each element applied in order. `[]` keeps them.
    public init(arrayLiteral elements: ModelTestingDiagnostics...) {
        self.init { base in elements.reduce(base) { $1.transform($0) } }
    }

    /// Applies this change to the enclosing scope's diagnostics.
    package func apply(to base: _DiagnosticBits) -> _DiagnosticBits {
        transform(base)
    }

    private static func adding(_ bits: _DiagnosticBits) -> Self {
        Self { $0.union(bits) }
    }

    /// Adds a report of what the categories the test's exhaustivity leaves out would have
    /// reported: with `exhaustivity: .off`, every unasserted change, event and probe call;
    /// with `.removing(.events)`, the unhandled events. Properties excluded with
    /// `@ModelExcluded`, a storage key's `excluded:` or a test-side `excluding:` are still not
    /// reported.
    public static var skippedAssertions: Self { adding(.skippedAssertions) }

    /// Adds a report of what each `settle()` discards when it resets the exhaustivity
    /// baseline: the changes, events and probe calls since the last assertion that no
    /// assertion consumed, whatever the test's exhaustivity.
    public static var settleDiscards: Self { adding(.settleDiscards) }

    /// Fails the test when it reads model state outside an `expect` predicate, while the
    /// model still has work running that then changes the value: the test read a value that
    /// was about to change, so it passes or fails by timing. On by default. Assert the value
    /// with `await expect { … }`, or wait with `await settle { … }` before reading.
    ///
    /// A read counts as the test's whatever path it takes (a property, a computed property,
    /// a model method that returns a value), except reads by an action such as
    /// `model.tapped()` deciding what to do (a method that returns nothing, or a call that also
    /// writes the model, starts a model task or sends an event) and by model code that runs on
    /// the test's task (`onActivate`, an awaited model method). Needs the per-test executor and symbol lookup
    /// (macOS 15+ and the other Apple platforms' matching releases); elsewhere nothing is
    /// reported.
    public static var racyReads: Self { adding(.racyReads) }

    /// Adds a report of a read of model state, made by the test outside an `expect`
    /// predicate, right after a `settle()` in the test body. The model is quiet then, so the
    /// value is stable: this is a style check that the assertion belongs in `expect`, which
    /// also counts the read for exhaustivity. A `settle()` in a helper the test calls is not
    /// one. Same platform needs as ``racyReads``.
    public static var readsAfterSettle: Self { adding(.readsAfterSettle) }

    /// Adds the exhaustivity audit, a measurement rather than a report: wherever an
    /// exhaustion check runs (after a passing `expect`, at the end of the test) and wherever
    /// `settle` resets, it works out what `.full` minus `.tasks` exhaustivity would report,
    /// whatever the test is configured with, and logs it as JSON lines to standard error, or
    /// to `SWIFT_MODEL_DIAGNOSTICS_LOG`. It never records an issue or changes an outcome.
    /// `scripts/exhaustivity-audit-summary` summarises the logs. Use it to measure a suite
    /// before making it exhaustive. Not part of ``all``.
    ///
    /// `SWIFT_MODEL_EXHAUSTIVITY=audit` and `SWIFT_MODEL_EXHAUSTIVITY_LOG=<path>` still turn it
    /// on for the whole process, the latter with its own log.
    public static var exhaustivityAudit: Self { adding(.exhaustivityAudit) }

    /// Adds every diagnostic that reports issues (not ``exhaustivityAudit``, which measures).
    public static var all: Self { adding(.all) }

    /// Turns every diagnostic off, including the defaults.
    public static var off: Self { Self { _ in [] } }

    /// Takes the given diagnostics away from the enclosing scope's.
    ///
    /// ```swift
    /// @Test(.modelTesting(diagnostics: .removing(.racyReads))) func stress() async { ... }
    /// ```
    public static func removing(_ diagnostics: Self) -> Self {
        let bits = diagnostics.transform([])
        return Self { $0.subtracting(bits) }
    }

    /// These diagnostics, then the given ones taken away.
    public func removing(_ diagnostics: Self) -> Self {
        let bits = diagnostics.transform([])
        return Self { transform($0).subtracting(bits) }
    }

    /// These diagnostics, then the given ones added.
    public func adding(_ diagnostics: Self) -> Self {
        Self { diagnostics.transform(transform($0)) }
    }
}

/// The diagnostics a test runs with, after every scope's change is applied.
package struct _DiagnosticBits: OptionSet, Sendable, Hashable {
    package let rawValue: Int

    package init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Reports what the categories the test's exhaustivity leaves out would have reported:
    /// with `exhaustivity: .off`, every unasserted change, event and probe call; with
    /// `.removing(.events)`, the unhandled events. Properties excluded with `@ModelExcluded`,
    /// a storage key's `excluded:` or a test-side `excluding:` are still not reported.
    package static let skippedAssertions = Self(rawValue: 1 << 0)

    /// Reports what each `settle()` discards when it resets the exhaustivity baseline: the
    /// changes, events and probe calls since the last assertion that no assertion consumed.
    /// The report is made whatever the test's exhaustivity, for the categories the settle resets.
    package static let settleDiscards = Self(rawValue: 1 << 1)

    /// Reports a read of model state, made by the test outside an `expect` predicate, while
    /// the model still had work running that then changed the value: the test read a value
    /// that was about to change, so it passes or fails by timing. A failure, unlike the
    /// other diagnostics. On by default.
    ///
    /// A read counts as the test's whatever path it takes (a property, a computed property,
    /// a model method that returns a value), except reads by an action such as
    /// `model.tapped()` deciding what to do (a method that returns nothing, or a call that also
    /// writes the model, starts a model task or sends an event) and by model code that runs on
    /// the test's task (`onActivate`, an awaited model method). Needs the per-test executor and symbol lookup
    /// (macOS 15+ and the other Apple platforms' matching releases); elsewhere nothing is
    /// reported.
    package static let racyReads = Self(rawValue: 1 << 2)

    /// Reports a read of model state, made by the test outside an `expect` predicate, right
    /// after a `settle()` in the test body. The model is quiet then, so the value is stable:
    /// this is a style check that the assertion belongs in `expect`, which also counts the
    /// read for exhaustivity. A `settle()` in a helper the test calls is not one. Off by
    /// default; same platform needs as ``racyReads``.
    package static let readsAfterSettle = Self(rawValue: 1 << 3)

    /// Measures what `.full` minus `.tasks` exhaustivity would report and logs it, without
    /// reporting anything (see `ExhaustivityAudit`).
    package static let exhaustivityAudit = Self(rawValue: 1 << 4)

    /// Every diagnostic that reports issues. The audit, a measurement, is left out.
    package static let all: Self = [.skippedAssertions, .settleDiscards, .racyReads, .readsAfterSettle]

    /// The diagnostics every model test has unless the environment says otherwise.
    package static let defaults: Self = [.racyReads]

    /// The diagnostics every test in the process starts with: ``defaults``, changed by
    /// `SWIFT_MODEL_DIAGNOSTICS`, a comma-separated list applied in order. A name adds that
    /// diagnostic (`settleDiscards`, `all`), `-name` removes it (`-racyReads`), and `none`
    /// removes them all, so `none,skippedAssertions` turns on only that one.
    /// The 1.8 variables `SWIFT_MODEL_EXHAUSTIVITY=audit` and `SWIFT_MODEL_EXHAUSTIVITY_LOG`
    /// still add ``exhaustivityAudit``, before the list is applied.
    package static let environment: Self = {
        let environment = ProcessInfo.processInfo.environment
        let legacyAudit = environment["SWIFT_MODEL_EXHAUSTIVITY"]?.lowercased() == "audit" || environment["SWIFT_MODEL_EXHAUSTIVITY_LOG"] != nil
        return parse(environment["SWIFT_MODEL_DIAGNOSTICS"], legacyAudit: legacyAudit)
    }()

    package static func parse(_ value: String?, legacyAudit: Bool = false) -> Self {
        var result = defaults
        if legacyAudit { result.insert(.exhaustivityAudit) }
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
            case "exhaustivityAudit": option = .exhaustivityAudit
            case "all": option = .all
            case "none": result = []; continue
            default: continue
            }
            if removing { result.subtract(option) } else { result.formUnion(option) }
        }
        return result
    }

    /// `SWIFT_MODEL_DIAGNOSTICS_LOG=<path>`: also append each diagnostic as a JSON line.
    package static let logPath: String? = ProcessInfo.processInfo.environment["SWIFT_MODEL_DIAGNOSTICS_LOG"]

    /// Where the exhaustivity audit writes: `SWIFT_MODEL_EXHAUSTIVITY_LOG` if set (1.8),
    /// otherwise ``logPath``; standard error when neither is.
    package static let auditLogPath: String? = ProcessInfo.processInfo.environment["SWIFT_MODEL_EXHAUSTIVITY_LOG"] ?? logPath
}

/// Records `message` as a warning in the running Swift Testing test. False when there is no
/// such test (XCTest), so the caller records it another way.
func _recordDiagnosticWarning(_ message: String, at fileAndLine: FileAndLine) -> Bool {
    #if canImport(Testing) && compiler(>=6) && !os(Android)
    guard Test.current != nil else { return false }
    Issue.record(
        Comment(rawValue: message),
        severity: .warning,
        sourceLocation: SourceLocation(
            fileID: "\(fileAndLine.fileID)", filePath: "\(fileAndLine.filePath)",
            line: Int(fileAndLine.line), column: Int(fileAndLine.column)
        )
    )
    return true
    #else
    return false
    #endif
}
