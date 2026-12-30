#if canImport(Testing) && compiler(>=6) && !os(Android)
import Foundation
import Testing
import IssueReporting
#if canImport(Dispatch)
import Dispatch
#endif

private func monotonicNanoseconds() -> UInt64 {
    #if canImport(Dispatch)
    return DispatchTime.now().uptimeNanoseconds
    #else
    return UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
    #endif
}

// MARK: - Global expect / require / settle / withExhaustivity

/// Asserts — within a `@Test(.modelTesting)` test — that all predicates in the builder
/// pass and that no unasserted side effects remain.
///
/// Mirrors the behaviour of Swift Testing's `#expect`: on failure the issue is recorded
/// but the test continues.
///
/// ```swift
/// @Test(.modelTesting) func example() async {
///     let model = CounterModel().withAnchor()
///     model.incrementTapped()
///     await expect { model.count == 1 }
/// }
/// ```
///
/// `expect` is **purely reactive**: it resolves the moment the predicate first
/// becomes true. If the predicate happens to be satisfied by the model's
/// *initial* state — before an async chain triggered by an earlier write has
/// run — it resolves immediately on that initial match. The next line of your
/// test then runs while the chain may still be in flight.
///
/// When that matters — i.e. when a *next* user action's behaviour depends on
/// the chain having completed (e.g. a guard reading a flag the chain
/// transiently writes) — use `settle { … }` instead. `settle` waits for the
/// model to become quiet *and* for your predicate to hold, which guarantees
/// the chain has finished before you proceed.
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function. Calling outside
///   a model testing scope reports an issue.
public func expect(
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    @AssertBuilder _ builder: @Sendable () -> AssertBuilder.Result
) async {
    guard let scope = _ModelTestingLocals.scope else {
        reportIssue("expect() must be called inside a @Test(.modelTesting) test function", fileID: fileID, filePath: filePath, line: line, column: column)
        return
    }
    await scope.assert(
        settleResetting: nil,
        fileID: fileID,
        filePath: filePath,
        line: line,
        column: column,
        predicates: builder()
    )
}

/// Single-predicate convenience overload of `expect` for a plain `Bool` expression.
///
/// ```swift
/// await expect(model.count == 1)
/// ```
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function.
@_disfavoredOverload
public func expect(
    _ predicate: @escaping @Sendable @autoclosure () -> Bool,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column
) async {
    await expect(fileID: fileID, filePath: filePath, line: line, column: column) {
        // An explicit `return` keeps the builder out, which would report a failure at this line.
        return AssertBuilder.buildExpression(predicate(), fileID: fileID, filePath: filePath, line: line, column: column)
    }
}

/// Single-predicate convenience overload of `expect` for a `TestPredicate`.
/// Provides a pretty-printed diff on failure.
///
/// ```swift
/// await expect(model.count == 1)
/// ```
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function.
public func expect(
    _ predicate: TestPredicate,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column
) async {
    await expect(fileID: fileID, filePath: filePath, line: line, column: column) {
        // An explicit `return` keeps the builder out, which would report a failure at this line.
        return AssertBuilder.buildExpression(predicate, fileID: fileID, filePath: filePath, line: line, column: column)
    }
}

// MARK: - settle

/// Waits for the model to become quiet — every spawned task body has started and
/// no writes, events, or probe calls have occurred for a short debounce window —
/// then resets selected exhaustivity categories so subsequent `expect {}` calls
/// start from a clean baseline.
///
/// `settle` is the **phase-boundary** verb. Use it when you want to separate one
/// chapter of behaviour (e.g. activation, or a previous user action's full
/// settle) from what you're about to assert, so the next `expect` doesn't see
/// state changes that belong to the previous chapter as "unasserted modifications".
///
/// Contrast with `expect`, which is purely reactive: it resolves the moment its
/// predicate is true, without waiting for spawned tasks to start or for the model
/// to become quiet, and it does *not* reset the exhaustivity baseline. Use `expect`
/// for assertions; reach for `settle` when you need a clean tracking slate.
///
/// Use `settle()` without predicates after anchoring to skip past activation side effects:
///
/// ```swift
/// @Test(.modelTesting) func example() async {
///     let model = ItemListModel().withAnchor()
///     await settle()  // activation did its thing — start fresh
///     model.selectItem(id: model.items[0].id)
///     await expect { model.selectedItem != nil }
/// }
/// ```
///
/// Pass a predicate to verify the model reached an expected state before resetting:
///
/// ```swift
/// await settle { model.items.count > 0 }
/// ```
///
/// Use `resetting:` to control which exhaustivity categories are reset. By default
/// all categories are reset. Pass a subset to keep tracking specific categories
/// across the settle boundary:
///
/// ```swift
/// await settle(resetting: .full.removing(.events)) { model.items.count > 0 }
/// // Events from activation are still tracked — assert them in the next expect.
/// await expect { model.didSend(.didLoad) }
/// ```
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function.
public func settle(
    resetting: Exhaustivity = .full,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    function: StaticString = #function,
    @AssertBuilder _ builder: @Sendable () -> AssertBuilder.Result
) async {
    guard let scope = _ModelTestingLocals.scope else {
        reportIssue("settle() must be called inside a @Test(.modelTesting) test function", fileID: fileID, filePath: filePath, line: line, column: column)
        return
    }
    let predicates = builder()
    await _RacyReads.$settleFunction.withValue("\(function)") {
        await scope.assert(
            settleResetting: resetting.apply(to: .full),
            fileID: fileID,
            filePath: filePath,
            line: line,
            column: column,
            predicates: predicates
        )
    }
}

/// Settles the model without any predicate — waits for activation tasks and idle cycle,
/// then resets selected exhaustivity categories.
///
/// ```swift
/// let model = MyModel().withAnchor()
/// await settle()  // skip past activation side effects
/// ```
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function.
public func settle(
    resetting: Exhaustivity = .full,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    function: StaticString = #function
) async {
    guard let scope = _ModelTestingLocals.scope else {
        reportIssue("settle() must be called inside a @Test(.modelTesting) test function", fileID: fileID, filePath: filePath, line: line, column: column)
        return
    }
    await _RacyReads.$settleFunction.withValue("\(function)") {
        await scope.assert(
            settleResetting: resetting.apply(to: .full),
            fileID: fileID,
            filePath: filePath,
            line: line,
            column: column,
            predicates: []
        )
    }
}

/// Single-predicate settling overload for a plain `Bool` expression.
///
/// ```swift
/// await settle(model.items.count > 0)
/// ```
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function.
@_disfavoredOverload
public func settle(
    _ predicate: @escaping @Sendable @autoclosure () -> Bool,
    resetting: Exhaustivity = .full,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    function: StaticString = #function
) async {
    await settle(resetting: resetting, fileID: fileID, filePath: filePath, line: line, column: column, function: function) {
        return AssertBuilder.buildExpression(predicate(), fileID: fileID, filePath: filePath, line: line, column: column)
    }
}

/// Single-predicate settling overload for a `TestPredicate`.
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function.
public func settle(
    _ predicate: TestPredicate,
    resetting: Exhaustivity = .full,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    function: StaticString = #function
) async {
    await settle(resetting: resetting, fileID: fileID, filePath: filePath, line: line, column: column, function: function) {
        return AssertBuilder.buildExpression(predicate, fileID: fileID, filePath: filePath, line: line, column: column)
    }
}

// MARK: - require

/// Unwraps an optional value — within a `@Test(.modelTesting)` test — waiting for it to
/// become non-nil.
///
/// Mirrors the behaviour of Swift Testing's `#require`: on failure the issue is recorded
/// and the test stops (throws). Returns the unwrapped value on success.
///
/// ```swift
/// @Test(.modelTesting) func example() async throws {
///     let model = MyModel().withAnchor()
///     model.loadButtonTapped()
///     let item = try await require(model.selectedItem)
///     await expect { item.name == "Expected" }
/// }
/// ```
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function. Calling outside
///   a model testing scope reports an issue and throws.
public func require<T>(
    _ expression: @escaping @Sendable @autoclosure () -> T?,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column
) async throws -> T {
    guard let scope = _ModelTestingLocals.scope else {
        reportIssue("require() must be called inside a @Test(.modelTesting) test function", fileID: fileID, filePath: filePath, line: line, column: column)
        throw UnwrapError()
    }
    return try await scope.require(
        expression,
        fileID: fileID,
        filePath: filePath,
        line: line,
        column: column
    )
}

/// Runs `body` with exhaustivity set by the given modifier for the active `.modelTesting` scope.
///
/// Any calls to `expect { }` inside `body` will use the modified exhaustivity. When `body`
/// returns the previous exhaustivity is restored.
///
/// Use absolute presets to override the current exhaustivity entirely:
/// ```swift
/// await withExhaustivity(.off) {
///     model.triggerSideEffects()  // nothing checked inside
/// }
/// ```
///
/// Use relative modifiers to adjust the current exhaustivity without replacing it:
/// ```swift
/// @Suite(.modelTesting(exhaustivity: .removing(.events)))
/// struct MyTests {
///     @Test func example() async {
///         // Add events back temporarily for this block:
///         await withExhaustivity(.adding(.events)) {
///             model.doSomething()
///             await expect { model.didSend(.tapped) }
///         }
///     }
/// }
/// ```
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function.
public func withExhaustivity(
    _ modifier: Exhaustivity,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    _ body: @Sendable () async throws -> Void
) async rethrows {
    guard let scope = _ModelTestingLocals.scope else {
        reportIssue("withExhaustivity() must be called inside a @Test(.modelTesting) test function", fileID: fileID, filePath: filePath, line: line, column: column)
        try await body()
        return
    }
    let previous = scope.exhaustivity
    scope.exhaustivity = modifier.apply(to: previous)
    defer { scope.exhaustivity = previous }
    try await body()
}

/// Runs `body` with some properties excluded from, or included in, exhaustivity for the active
/// `.modelTesting` scope, on top of whatever the enclosing traits set.
///
/// ```swift
/// await withExhaustivity(excluding: \EditorModel.lastOriginSample) {
///     model.scrub(to: 3)   // writes to lastOriginSample are not reported inside
/// }
/// await withExhaustivity(including: \Player.scenarioLog) {
///     model.play()         // even though Player.scenarioLog is @ModelExcluded
/// }
/// ```
///
/// A `\Model.property` key path names that property on every instance of the model type; a
/// `\EnvironmentKeys.x`, `\LocalKeys.x` or `\PreferenceKeys.x` key path names that storage key
/// on every model. The innermost scope that names a property wins (this block over the test
/// over the suite), and `including:` beats both an outer `excluding:` and `@ModelExcluded`.
///
/// The exclusions apply to writes made while `body` runs; they are removed when it returns.
///
/// > Important: Must be called inside a `@Test(.modelTesting)` function.
public func withExhaustivity(
    excluding: (AnyKeyPath & Sendable)...,
    including: (AnyKeyPath & Sendable)...,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    body: @Sendable () async throws -> Void
) async rethrows {
    try await _withExclusions(excluding: excluding, including: including, fileID: fileID, filePath: filePath, line: line, column: column, body)
}

/// Runs `body` with exhaustivity set by `modifier`, and some properties excluded from, or
/// included in, it. See ``withExhaustivity(excluding:including:fileID:filePath:line:column:body:)``.
public func withExhaustivity(
    _ modifier: Exhaustivity,
    excluding: (AnyKeyPath & Sendable)...,
    including: (AnyKeyPath & Sendable)...,
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    body: @Sendable () async throws -> Void
) async rethrows {
    try await withExhaustivity(modifier, fileID: fileID, filePath: filePath, line: line, column: column) {
        try await _withExclusions(excluding: excluding, including: including, fileID: fileID, filePath: filePath, line: line, column: column, body)
    }
}

private func _withExclusions(
    excluding: [AnyKeyPath & Sendable],
    including: [AnyKeyPath & Sendable],
    fileID: StaticString,
    filePath: StaticString,
    line: UInt,
    column: UInt,
    _ body: @Sendable () async throws -> Void
) async rethrows {
    guard let scope = _ModelTestingLocals.scope else {
        reportIssue("withExhaustivity() must be called inside a @Test(.modelTesting) test function", fileID: fileID, filePath: filePath, line: line, column: column)
        try await body()
        return
    }
    let previous = scope.exclusionLayers
    scope.exclusionLayers = previous + [ExclusionLayer(excluding: excluding, including: including)]
    defer { scope.exclusionLayers = previous }
    try await body()
}

// MARK: - withModelTesting scope function

/// Creates an inline model-testing scope for exhaustive testing within a single test function.
///
/// Use `withModelTesting` instead of `@Test(.modelTesting)` when you need to assert on
/// deallocation side-effects — because the scope tears the model down when the closure
/// returns, before the test function exits.
///
/// ```swift
/// @Test func testTeardown() async {
///     let testResult = TestResult()
///     await withModelTesting {
///         let model = TrackedModel().withAnchor {
///             $0.testResult = testResult
///         }
///         await expect { model.count == 0 }
///     }
///     // Model is torn down — onCancel callbacks have fired.
///     #expect(testResult.value.contains("done"))
/// }
/// ```
///
/// `withAnchor()` called inside the closure automatically connects to the scope.
/// Use the global `expect { }` and `require(_:)` functions to make assertions.
/// Exhaustion is checked when the closure returns, then all background teardown work
/// completes before `withModelTesting` itself returns.
///
/// Dependency overrides passed here are applied before any overrides in `withAnchor()`,
/// so `withAnchor`-level overrides win (same precedence as `.modelTesting(dependencies:)`).
///
/// Exhaustivity and dependencies both inherit from the enclosing scope, so a scope
/// nested in a `@Suite(.modelTesting(exhaustivity: .off))` runs at `.off` too. Pass an
/// absolute preset to override that deliberately.
///
/// - Parameters:
///   - exhaustivity: Exhaustivity modifier to apply. Defaults to `.inherited` — the
///     enclosing scope's exhaustivity, or `.full` when there is no enclosing scope. Pass
///     an absolute preset (`.off`, `.full`, `.state`) to override the inherited value, or
///     a relative modifier (`.removing(.events)`) to compose with it.
///   - dependencies: A closure to override dependencies for all models anchored in this scope.
///   - excluding: Properties and storage keys whose unasserted writes are not reported in
///     this scope, as for `.modelTesting(excluding:)`.
///   - including: Properties and storage keys that are reported in this scope even though
///     an enclosing scope or `@ModelExcluded` excludes them.
///   - diagnostics: Extra reports to turn on, recorded as warnings that never fail the
///     test. Added to the enclosing scope's.
///   - body: The test body. Call `withAnchor()` inside to connect a model to the scope.
///
/// Exclusions stack like the trait's: the innermost scope that names a property wins.
public func withModelTesting(
    exhaustivity: Exhaustivity = .inherited,
    dependencies: @escaping @Sendable (inout ModelDependencies) -> Void = { _ in },
    excluding: [AnyKeyPath & Sendable] = [],
    including: [AnyKeyPath & Sendable] = [],
    diagnostics: ModelTestingDiagnostics = [],
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    _ body: @Sendable () async throws -> Void
) async rethrows {
    try await _withModelTestingImpl(
        modifier: exhaustivity,
        dependencies: dependencies,
        excluding: excluding,
        including: including,
        diagnostics: diagnostics,
        fileID: fileID, filePath: filePath, line: line, column: column,
        body
    )
}

/// Creates an inline model-testing scope with an exhaustivity modifier.
///
/// The modifier is applied on top of the enclosing scope's exhaustivity, so nested
/// calls compose rather than reset:
///
/// ```swift
/// @Suite(.modelTesting(exhaustivity: .removing(.events)))
/// struct MyTests {
///     @Test func example() async {
///         await withModelTesting(exhaustivity: .removing(.tasks)) {
///             // exhaustivity = .full − .events − .tasks
///             let model = MyModel().withAnchor()
///             await expect { model.state == .ready }
///         }
///     }
/// }
/// ```
///
/// - Parameters:
///   − modifier: Applied on top of the enclosing scope's exhaustivity.
///   - dependencies: A closure to override dependencies for all models anchored in this scope.
///   - excluding: Properties and storage keys whose unasserted writes are not reported in
///     this scope.
///   - including: Properties and storage keys that are reported in this scope even though
///     an enclosing scope or `@ModelExcluded` excludes them.
///   - diagnostics: Extra reports to turn on, recorded as warnings that never fail the
///     test. Added to the enclosing scope's.
///   - body: The test body. Call `withAnchor()` inside to connect a model.
@available(*, deprecated, renamed: "withModelTesting(exhaustivity:dependencies:excluding:including:diagnostics:fileID:filePath:line:column:_:)", message: "Pass the exhaustivity with its label: withModelTesting(exhaustivity: .off) { … }")
public func withModelTesting(
    _ modifier: Exhaustivity,
    dependencies: @escaping @Sendable (inout ModelDependencies) -> Void = { _ in },
    excluding: [AnyKeyPath & Sendable] = [],
    including: [AnyKeyPath & Sendable] = [],
    diagnostics: ModelTestingDiagnostics = [],
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    _ body: @Sendable () async throws -> Void
) async rethrows {
    try await _withModelTestingImpl(
        modifier: modifier,
        dependencies: dependencies,
        excluding: excluding,
        including: including,
        diagnostics: diagnostics,
        fileID: fileID, filePath: filePath, line: line, column: column,
        body
    )
}

private func _withModelTestingImpl(
    modifier: Exhaustivity,
    dependencies: @escaping @Sendable (inout ModelDependencies) -> Void,
    excluding: [AnyKeyPath & Sendable],
    including: [AnyKeyPath & Sendable],
    diagnostics: ModelTestingDiagnostics,
    fileID: StaticString,
    filePath: StaticString,
    line: UInt,
    column: UInt,
    _ body: @Sendable () async throws -> Void
) async rethrows {
    let parentExhaustivity = _ModelTestingLocals.scope?.exhaustivity ?? .full
    let resolvedExhaustivity = modifier.apply(to: parentExhaustivity)
    // Compose with parent scope's dependencies so inner scopes inherit outer ones.
    // Inner dependencies are applied last so they win over the parent's (same precedence
    // as withAnchor-level overrides winning over scope-level overrides).
    let parentDependencies: @Sendable (inout ModelDependencies) -> Void
    if let parentScope = _ModelTestingLocals.scope as? _PendingModelTestScope {
        parentDependencies = parentScope.dependencies
    } else {
        parentDependencies = { _ in }
    }
    let mergedDependencies: @Sendable (inout ModelDependencies) -> Void = { deps in
        parentDependencies(&deps)
        dependencies(&deps)
    }
    // When this scope resolves to something other than what it inherited, the resulting
    // exhaustion failures are reported at the `withAnchor()` line and mention neither the
    // policy nor its origin — which reads as "the enclosing suite trait didn't apply here".
    // Name the scope instead. Nothing is attached when the scope simply inherits (the
    // default), so ordinary failures are unchanged.
    let exhaustionNote: String? = {
        guard _ModelTestingLocals.scope != nil, resolvedExhaustivity != parentExhaustivity else { return nil }
        return """
            (Exhaustivity here is \(resolvedExhaustivity), set by the withModelTesting scope at \
            \(fileID):\(line) — it overrides the enclosing scope's \(parentExhaustivity). \
            Omit the exhaustivity argument to inherit instead.)
            """
    }()
    // Exclusions stack on the enclosing scope's, as nested traits do: the innermost scope
    // that names a property wins.
    var exclusionLayers = _ModelTestingLocals.scope?.exclusionLayers ?? []
    if !excluding.isEmpty || !including.isEmpty {
        exclusionLayers.append(ExclusionLayer(excluding: excluding, including: including))
    }
    let parentDiagnostics = (_ModelTestingLocals.scope as? _PendingModelTestScope)?.diagnostics ?? _DiagnosticBits.environment
    let pending = _PendingModelTestScope(
        exhaustivity: resolvedExhaustivity,
        dependencies: mergedDependencies,
        exclusionLayers: exclusionLayers,
        diagnostics: diagnostics.apply(to: parentDiagnostics),
        exhaustionNote: exhaustionNote
    )
    let execBox = _makeTestExecutorBox()
    defer { _retireTestExecutorBox(execBox) }
    var testQueue = BackgroundCallQueue()
    testQueue.testExecutorBox = execBox
    try await _BackgroundCallLocals.$queue.withValue(testQueue) {
        try await _TestExecutorBox.$current.withValue(execBox) {
            _markTestBodyTask(of: execBox)
            try await _ModelTestingLocals.$scope.withValue(pending) {
                try await body()
            }
            if let concrete = pending.concrete, let fl = pending.registrationFileAndLine {
                await concrete.checkExhaustion(at: fl)
            }
        }
    }
}

// MARK: - ModelTestingTrait

/// The trait that activates SwiftModel's testing infrastructure for a `@Test` or `@Suite`.
///
/// Use `.modelTesting` (or `.modelTesting(exhaustivity:)` / `.modelTesting(_:)`) as the
/// trait argument. Calling `withAnchor()` inside the test body automatically connects the
/// model and enables the global `expect { }`, `require(_:)`, and `withExhaustivity(_:_:)`
/// functions.
///
/// You do not usually reference `ModelTestingTrait` by name — use the `.modelTesting`
/// factory on `Trait` instead.
public struct ModelTestingTrait: Sendable {
    /// The exhaustivity modifier applied relative to the enclosing scope's exhaustivity.
    let modifier: Exhaustivity
    let dependencies: @Sendable (inout ModelDependencies) -> Void
    /// This trait's `excluding:` / `including:` key paths; nil when it has none.
    let exclusions: ExclusionLayer?
    /// This trait's diagnostics, added to the enclosing scope's.
    let diagnostics: ModelTestingDiagnostics

    init(
        modifier: Exhaustivity,
        dependencies: @escaping @Sendable (inout ModelDependencies) -> Void,
        excluding: [AnyKeyPath & Sendable] = [],
        including: [AnyKeyPath & Sendable] = [],
        diagnostics: ModelTestingDiagnostics = []
    ) {
        self.modifier = modifier
        self.dependencies = dependencies
        self.diagnostics = diagnostics
        self.exclusions = excluding.isEmpty && including.isEmpty ? nil : ExclusionLayer(excluding: excluding, including: including)
    }
}

#if swift(>=6.1)
extension ModelTestingTrait: TestScoping, TestTrait, SuiteTrait {
    public var isRecursive: Bool { true }

    public func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        // Compose with any enclosing scope's exhaustivity so nested traits stack correctly:
        // @Suite(.modelTesting(exhaustivity: .removing(.events)))  → .full − .events
        // @Test(.modelTesting(exhaustivity: .removing(.tasks))) → (.full − .events) − .tasks
        let parentExhaustivity = _ModelTestingLocals.scope?.exhaustivity ?? .full
        let resolvedExhaustivity = modifier.apply(to: parentExhaustivity)
        // Test-side `excluding:` / `including:` stack the same way: this trait's layer goes on
        // top of the enclosing scopes', so the innermost scope that names a property wins.
        var exclusionLayers = _ModelTestingLocals.scope?.exclusionLayers ?? []
        if let exclusions { exclusionLayers.append(exclusions) }
        // Diagnostics add up: a nested trait turns more on, never fewer.
        let parentDiagnostics = (_ModelTestingLocals.scope as? _PendingModelTestScope)?.diagnostics ?? _DiagnosticBits.environment
        let pending = _PendingModelTestScope(
            exhaustivity: resolvedExhaustivity,
            dependencies: dependencies,
            exclusionLayers: exclusionLayers,
            diagnostics: diagnostics.apply(to: parentDiagnostics)
        )
        // Give each test its own BackgroundCallQueue so parallel tests cannot observe
        // each other's in-flight Observed pipeline updates.
        let testTag = test.name
        // With SWIFT_MODEL_STALL_SAMPLE_DIR set, a test still running past the threshold gets
        // the process's stacks sampled (see `_StallWatchdog`).
        let stallToken = _StallWatchdog.shared?.testStarted(name: ExhaustivityAudit.TestInfo(test).id)
        defer { if let stallToken { _StallWatchdog.shared?.testEnded(stallToken) } }
        let execBox = _makeTestExecutorBox()
        defer { _retireTestExecutorBox(execBox) }
        let waitLog = _TestWaitLog()
        var testQueue = BackgroundCallQueue()
        testQueue.testExecutorBox = execBox
        try await _BackgroundCallLocals.$queue.withValue(testQueue) {
            // Per-test wall-clock cap.
            //
            // Races the test body + checkExhaustion against a kernel timer. On
            // timeout the body task is cancelled — all wait primitives use
            // `withTaskCancellationHandler` to resume parked continuations on
            // cancellation, so the body actually unwinds rather than hanging
            // indefinitely while we just record an issue.
            //
            // A correct test under any load completes well under the cap.
            // Hitting it means: deadlock, runaway loop, or a contract-
            // violating predicate that doesn't react to model state. In all
            // three the test should fail explicitly rather than hang.
            //
            // When the executor drive is active (`execBox != nil`, flag on,
            // macOS 15+), the cap is an INACTIVITY WATCHDOG keyed on this test's
            // own executor activity rather than an absolute deadline: under
            // full-parallel a healthy test's jobs queue behind hundreds on the
            // shared drain queue, so wall-clock-to-drain legitimately exceeds an
            // absolute 30 s — but the test is still making progress. The
            // watchdog resets its window on every executor advance and only
            // fires after a full window of NO activity (a genuine stall). Flag
            // off ⇒ `activityProbe` is nil ⇒ the original absolute cap, unchanged.
            // The probe is the union of every progress conduit this test's
            // work can flow through: the drain executor (enqueues/completions)
            // AND the scope's `progressNs` (model activity, main/background
            // observation drains — the same conduits the drive's fixpoint
            // check waits on). Executor activity alone under-counts: a test
            // legitimately parked on a starved main-thread drain (several
            // saturated test processes sharing one machine) shows no executor
            // activity for the whole stall and was declared "inactive" —
            // trait-cap cascades observed in the field (a downstream app,
            // 2026-08). With the union, a test is only inactive when NOTHING
            // of its own moves for a full window.
            let activityProbe: (@Sendable () -> UInt64)?
            #if canImport(Dispatch)
            if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *),
               let exec = execBox as? _DrainTestExecutor {
                activityProbe = { max(exec.watchdogActivityNs, pending.progressNs) }
            } else {
                activityProbe = nil
            }
            #else
            activityProbe = nil
            #endif
            try await withoutActuallyEscaping(function) { escapingFunction in
                try await _withTestTimeout(seconds: ModelTestingTraitOptions.testWallClockSeconds, testTag: testTag, activityProbe: activityProbe, allowanceSeconds: ModelTestingTraitOptions.testAllowanceSeconds, stuckDescription: { _stuckDescription(waitLog: waitLog, executorBox: execBox) }) {
                    try await _TestWaitLog.$current.withValue(waitLog) { try await _TestExecutorBox.$current.withValue(execBox) {
                        _markTestBodyTask(of: execBox)
                        try await ExhaustivityAudit.$currentTest.withValue(ExhaustivityAudit.TestInfo(test)) {
                            try await _ModelTestingLocals.$scope.withValue(pending) {
                                try await escapingFunction()
                            }
                        }
                        // After the test body completes, run exhaustion check (still inside the
                        // test-local queue scope so any teardown backgroundCall work uses testQueue).
                        if let concrete = pending.concrete, let fl = pending.registrationFileAndLine {
                            await concrete.checkExhaustion(at: fl)
                        }
                    } }
                }
            }
        }
    }
}

extension ExhaustivityAudit.TestInfo {
    /// Names `test` for the exhaustivity audit log: `Module/Suite.testName()`, and its suite.
    init(_ test: Test) {
        let components = test.id.nameComponents
        self.init(
            id: "\(test.id.moduleName)/\(components.joined(separator: "."))",
            suite: components.dropLast().joined(separator: ".")
        )
    }
}

// `ModelTestingTraitOptions` is defined in
// `Sources/SwiftModel/Internal/ModelTestingTraitOptions.swift` so it can be
// referenced from non-trait files (e.g. `WaitUntilCallback.swift`) that
// must compile on platforms without `swift-testing` (Android, WASM).

/// Races `body` against a per-test wall-clock timer. Whichever finishes first
/// wins; the other is cancelled.
///
/// **Cancellation propagation**: when the timer fires, `cancelAll()` cancels
/// the body task. The body's wait primitives (`TestAccess.awaitPredicate`,
/// `TestAccess.awaitQuietWindow`, `callQueueWaitUntilIdle`,
/// `callQueueWaitForCurrentItems`) all use `withTaskCancellationHandler` to
/// resume their parked continuations on cancellation — so the body actually
/// unwinds rather than hanging while we record an issue.
///
/// **Timer source**: uses `GlobalTickScheduler` (GCD-backed) instead of
/// `Task.sleep`. Task.sleep is scheduled on the Swift cooperative pool, which
/// can be starved when many parallel tests fan out hundreds of tasks — in
/// which case the trait cap silently fails to fire and a hung test runs
/// indefinitely. GCD timers fire from their own thread pool, immune to
/// cooperative-pool saturation.
///
/// On timeout, calls `Issue.record(_:)` so the failure surfaces in the
/// swift-testing report, then throws `_TestTimeoutError` to abort.
///
/// `package` so the test target can drive this directly to validate the
/// safety net (`Tests/SwiftModelTests/ReactiveWaitInfrastructureTests.swift`).
/// Set `reportIssueOnTimeout: false` from validation tests so the
/// `reportIssue(_:)` call doesn't pollute the test's own issue list.
/// - Parameter activityProbe: when non-nil, the cap is an INACTIVITY WATCHDOG
///   rather than an absolute deadline. The probe returns the monotonic-ns of
///   this test's most recent progress (executor enqueue/completion, or `now`
///   while busy). The timer fires `seconds` after the *last* observed activity,
///   so a slow-but-progressing test under load never trips; only `seconds` of
///   genuine inactivity does. Nil ⇒ the original absolute deadline (flag-off /
///   pre-macOS-15 path, unchanged).
@Sendable
package func _withTestTimeout<R: Sendable>(
    seconds: Double,
    testTag: String,
    reportIssueOnTimeout: Bool = true,
    activityProbe: (@Sendable () -> UInt64)? = nil,
    allowanceSeconds: Double? = nil,
    stuckDescription: @escaping @Sendable () -> String = { "" },
    fileID: StaticString = #fileID,
    filePath: StaticString = #filePath,
    line: UInt = #line,
    column: UInt = #column,
    _ body: @Sendable @escaping () async throws -> R
) async throws -> R {
    let windowNs = UInt64(seconds * 1_000_000_000)
    let startNs = monotonicNanoseconds()
    let deadlineNs = startNs + windowNs
    // Reporting a failure needs a thread of the Swift concurrency pool. When the process is too
    // stuck to give one, say it on standard error before the outside limit ends the process.
    let lastResort = _LastResortReport()
    if let allowanceSeconds, reportIssueOnTimeout {
        let failAfter = ModelTestingTraitOptions.deadline(aheadOfAllowance: allowanceSeconds)
        lastResort.arm(deadlineNs: startNs &+ UInt64((failAfter + (allowanceSeconds - failAfter) / 2) * 1_000_000_000)) {
            "[SwiftModel] test=\"\(testTag)\" is about to reach its \(_wholeSeconds(allowanceSeconds)) allowance, and the process is too stuck to record the failure.\n\(stuckDescription())"
        }
    }
    defer { lastResort.disarm() }
    return try await withThrowingTaskGroup(of: _TimedResult<R>.self) { group in
        group.addTask {
            let result = try await body()
            return .body(result)
        }
        group.addTask {
            if let activityProbe {
                await _parkUntilInactiveOrCancel(windowNs: windowNs, activityProbe: activityProbe)
            } else {
                await _parkUntilDeadlineOrCancel(deadlineNs: deadlineNs)
            }
            // The park also returns when the TASK IS CANCELLED (an external
            // kill — e.g. xcodebuild's per-test allowance — or the sibling
            // watchdog winning). A cancelled watchdog must not masquerade as
            // an elapsed one: it races the body's (slower) cancellation
            // unwind through `group.next()` and used to win, stamping a
            // spurious `[TRAIT timeout]` over the real cause. Observed in the
            // wild as `exceeded 150 s` / `ran 1500 s` reports inside a run
            // only 280 s old.
            return Task.isCancelled ? .cancelled : .timeout(.window)
        }
        if activityProbe != nil {
            // BACKSTOP for what the inactivity watchdog cannot see: work that never
            // stops. It was added for a DEADLOCK, measured before the watchdog could see one:
            //
            // `activityNs` reports `now` whenever `outstanding > 0`, and a job that
            // deadlocks never returns from `runSynchronously`, so `outstanding` never
            // drops. The probe therefore reports "actively working" forever and the
            // window never elapses — the hang detector is disabled by the hang.
            // Measured: two model tasks deadlocked against each other ran ~8 minutes
            // with no result and no `[TRAIT timeout]` against a 30 s cap, and would
            // have run indefinitely.
            //
            // A blocked job no longer counts as activity (`watchdogActivityNs` looks at its
            // thread's CPU use), so a deadlock is now caught by the watchdog. This stays for
            // a job that spins, which looks exactly like a long computation.
            //
            // The `outstanding > 0 ⇒ now` rule is NOT the bug and is left alone: it
            // exists so a healthy-but-slow test whose jobs queue behind hundreds on
            // the shared drain queue doesn't trip, and a process-global activity
            // signal was deliberately rejected because it stops catching one hung
            // test while the rest of the suite is busy (see `activityNs`). Telling a
            // deadlock apart from a long computation is undecidable in general, so
            // rather than make detection cleverer — and risk failing healthy tests,
            // which is worse than the hang — this only guarantees TERMINATION via a
            // ceiling no test finishing in a sane time can reach.
            //
            // Counted in served time like the window, or a busy machine would reach it first.
            // Twice as long in real time ends a process so stuck that served time stands still.
            let ceilingNs = windowNs &* UInt64(_traitAbsoluteCeilingMultiple)
            group.addTask {
                await _parkUntilServedOrCancel(ns: ceilingNs, realDeadlineNs: startNs &+ 2 &* ceilingNs)
                return Task.isCancelled ? .cancelled : .timeout(.absoluteCeiling)
            }
        }
        if let allowanceSeconds {
            let failAfter = ModelTestingTraitOptions.deadline(aheadOfAllowance: allowanceSeconds)
            let allowanceDeadlineNs = startNs &+ UInt64(failAfter * 1_000_000_000)
            group.addTask {
                await _parkUntilDeadlineOrCancel(deadlineNs: allowanceDeadlineNs)
                return Task.isCancelled ? .cancelled : .timeout(.allowance)
            }
        }
        // Consume children until the body or a GENUINE timeout resolves. A
        // `.cancelled` watchdog (unparked by external cancellation, not by its
        // deadline) is skipped: the body is unwinding and will surface the
        // cancellation itself — via its thrown `CancellationError` (rethrown
        // here by `group.next()`) or its normal return value. Reporting the
        // watchdog's message there would stamp a spurious `[TRAIT timeout]`
        // over the real cause.
        var first: _TimedResult<R>? = nil
        while first == nil {
            guard let next = try await group.next() else {
                // All children drained without a body result or genuine
                // timeout — only possible when everything was cancelled.
                throw CancellationError()
            }
            if case .cancelled = next { continue }
            first = next
        }
        lastResort.disarm()
        // Before `cancelAll`, which ends the wait it describes.
        var stuck = ""
        if case .timeout = first!, reportIssueOnTimeout { stuck = "\n" + stuckDescription() }
        group.cancelAll()
        switch first! {
        case .body(let value):
            return value
        case .cancelled:
            throw CancellationError()   // unreachable: filtered above
        case .timeout(let kind):
            // The limit that fired says little about when: a window starts over with every
            // activity, so a test can run for minutes before it goes quiet for 30 s.
            let elapsedSeconds = Double(monotonicNanoseconds() &- startNs) / 1_000_000_000
            let elapsed = _wholeSeconds(elapsedSeconds)
            if reportIssueOnTimeout {
                _StallWatchdog.shared?.requestReport(reason: "[TRAIT timeout] test=\"\(testTag)\"")
                switch kind {
                case .window:
                    let what = activityProbe == nil ? "ran for more than \(seconds) s" : "did nothing for \(seconds) s, \(elapsed) after it started"
                    reportIssue(
                        "[TRAIT timeout] test=\"\(testTag)\" \(what). " +
                        "A correct test should complete in milliseconds even under heavy CI load. " +
                        "Hitting this cap surfaces a real bug: deadlock, runaway loop, or a " +
                        "predicate that doesn't react to model state (contract violation).\(stuck)",
                        fileID: fileID, filePath: filePath, line: line, column: column
                    )
                case .absoluteCeiling:
                    let ceilingSeconds: Double = seconds * Double(_traitAbsoluteCeilingMultiple)
                    var message = "[TRAIT timeout — ABSOLUTE CEILING] test=\"\(testTag)\" ran "
                    message += "\(ceilingSeconds) s of machine time (\(elapsed) on the clock) without completing, and the inactivity watchdog "
                    message += "never fired. That combination is diagnostic: the executor reported "
                    message += "itself busy the whole time. Usually a task never stopped running: a "
                    message += "busy loop, such as a timer loop sleeping on a clock that returns at "
                    message += "once (an `ImmediateClock`). `sample <pid>` shows the loop. (A task "
                    message += "blocked in a deadlock uses no CPU and is reported much earlier.)"
                    message += stuck
                    reportIssue(
                        "\(message)",
                        fileID: fileID, filePath: filePath, line: line, column: column
                    )
                case .allowance:
                    reportIssue(
                        "[TRAIT timeout] test=\"\(testTag)\" was still running after \(elapsed), shortly before its " +
                        "\(_wholeSeconds(allowanceSeconds ?? 0)) allowance (SWIFT_MODEL_TEST_ALLOWANCE), so it is failed " +
                        "here, while the failure can still say where it was.\(stuck)",
                        fileID: fileID, filePath: filePath, line: line, column: column
                    )
                }
            }
            throw _TestTimeoutError(testTag: testTag, kind: kind, seconds: seconds, elapsedSeconds: elapsedSeconds)
        }
    }
}

/// How many inactivity windows a test may burn before the absolute ceiling fires.
///
/// Only reachable when the executor drive is installed (otherwise the cap is already
/// absolute). Sized so no healthy test can reach it: the watchdog fires after one
/// window of genuine quiet, so reaching `multiple × window` means the executor claimed
/// to be busy for the entire span — the deadlock signature described at the use site.
/// The value lives in `ModelTestingTraitOptions` so the executor drive (compiled on
/// every platform) can derive its own last-resort ceiling from the same constant.
let _traitAbsoluteCeilingMultiple = ModelTestingTraitOptions.absoluteCeilingMultiple

package enum _TimedResult<T: Sendable>: Sendable {
    case body(T)
    case timeout(_TimeoutKind)
    /// A watchdog child unparked by CANCELLATION rather than its deadline —
    /// carries no verdict; the consumer skips it and keeps waiting for the
    /// body (whose thrown `CancellationError` reports the real cause).
    case cancelled
}

package enum _TimeoutKind: Sendable {
    /// The normal cap — absolute deadline, or one full window of executor inactivity.
    case window
    /// Shortly before the limit something outside SwiftModel puts on the test.
    case allowance
    /// The deadlock backstop: the executor claimed to be busy for the entire ceiling.
    case absoluteCeiling
}

/// Where a timed-out test was stuck: the wait it was in, and any task blocking its thread.
@Sendable
private func _stuckDescription(waitLog: _TestWaitLog, executorBox: (any Sendable)?) -> String {
    var lines = [waitLog.description]
    #if canImport(Dispatch)
    if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *),
       let executor = executorBox as? _DrainTestExecutor,
       let blocked = executor.blockedJobsDescription(forAtLeast: 1) {
        lines.append(blocked)
    }
    #endif
    return lines.joined(separator: "\n")
}

/// Writes one message to standard error at a deadline, unless disarmed first. Runs on the
/// timer's own thread, so it works when nothing else in the process does.
final class _LastResortReport: @unchecked Sendable {
    // @unchecked: `cancel` and `done` are guarded by `lock`.
    private let lock = NSLock()
    private var cancel: (@Sendable () -> Void)?
    private var done = false

    func arm(
        deadlineNs: UInt64,
        write output: @escaping @Sendable (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) },
        message: @escaping @Sendable () -> String
    ) {
        #if canImport(Dispatch)
        let cancel = GlobalTickScheduler.shared.schedule(deadlineNs: deadlineNs) { [self] in
            let write = lock.withLock { () -> Bool in
                defer { done = true }
                return !done
            }
            if write { output(message()) }
        }
        lock.withLock { self.cancel = cancel }
        #endif
    }

    func disarm() {
        let cancel = lock.withLock { () -> (@Sendable () -> Void)? in
            done = true
            defer { self.cancel = nil }
            return self.cancel
        }
        cancel?()
    }
}

package struct _TestTimeoutError: Error, Equatable, CustomStringConvertible {
    package let testTag: String
    package let kind: _TimeoutKind
    /// The inactivity window (or, without one, the time limit).
    package let seconds: Double
    /// How long the test had run when it timed out.
    package let elapsedSeconds: Double

    package var description: String {
        let reason = switch kind {
        case .window: "the limit is \(seconds) s without activity"
        case .allowance: "it was close to its SWIFT_MODEL_TEST_ALLOWANCE"
        case .absoluteCeiling: "it never stopped being busy"
        }
        return "Test \"\(testTag)\" timed out after \(_wholeSeconds(elapsedSeconds)): \(reason)"
    }
}

#if canImport(Dispatch)
/// Park the calling Task until either:
///   • the deadline elapses (GlobalTickScheduler fires) — returns
///   • the Task is cancelled — returns
///
/// Used by `_withTestTimeout` to wait out the wall-clock cap on a
/// GCD-backed timer, NOT `Task.sleep`. The cooperative pool can be
/// starved by parallel test fan-out (each test starts ~70 in-process
/// tasks; 100 parallel tests = 7000 tasks competing for ~10 cooperative
/// threads). When that happens, `Task.sleep` doesn't fire — so the
/// trait cap silently doesn't enforce its bound and hung tests can
/// run indefinitely. GCD has its own thread pool, unaffected by
/// cooperative saturation.
@Sendable
private func _parkUntilDeadlineOrCancel(deadlineNs: UInt64) async {
    // Shared state across the continuation body, the timer callback,
    // and the cancellation handler. Class so all three can capture by
    // reference. NSLock protects the fields — short critical sections,
    // no async work inside.
    final class State: @unchecked Sendable {
        var cont: CheckedContinuation<Void, Never>?
        var cancel: (@Sendable () -> Void)?
        var resumed: Bool = false
    }
    let state = State()
    let lock = NSLock()

    await withTaskCancellationHandler {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            // If the task is already cancelled, short-circuit.
            let immediateResume = lock.withLock { () -> Bool in
                if state.resumed { return true }  // defensive
                if Task.isCancelled {
                    state.resumed = true
                    return true
                }
                state.cont = cont
                return false
            }
            if immediateResume {
                cont.resume()
                return
            }
            // Register the timer. The callback resumes the continuation
            // exactly once. The cancellation handler (below) also resumes
            // exactly once — `state.resumed` ensures at-most-once.
            let cancel = GlobalTickScheduler.shared.schedule(deadlineNs: deadlineNs) {
                let toResume = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                    guard !state.resumed, let c = state.cont else { return nil }
                    state.resumed = true
                    state.cont = nil
                    state.cancel = nil
                    return c
                }
                toResume?.resume()
            }
            // Race: cancellation could have fired before we got here.
            // Store the cancel handle and re-check. If onCancel already
            // ran (state.resumed == true), call cancel immediately.
            let needsImmediateCancel = lock.withLock { () -> Bool in
                if state.resumed {
                    // onCancel ran between our isCancelled check and now.
                    // We still need to release the scheduler entry.
                    return true
                }
                state.cancel = cancel
                return false
            }
            if needsImmediateCancel {
                cancel()
            }
        }
    } onCancel: {
        let (toResume, cancel) = lock.withLock { () -> (CheckedContinuation<Void, Never>?, (@Sendable () -> Void)?) in
            if state.resumed { return (nil, nil) }
            let c = state.cont
            let k = state.cancel
            state.cont = nil
            state.cancel = nil
            state.resumed = true
            return (c, k)
        }
        cancel?()
        toResume?.resume()
    }
}

/// Inactivity-watchdog variant of `_parkUntilDeadlineOrCancel`: returns once
/// `activityProbe()` has not advanced for a full `windowNs`, or the Task is
/// cancelled. Re-arms on every advance, so a test that keeps making executor
/// progress under heavy parallel load never trips — only a genuine stall does.
///
/// Implemented as a re-checking loop over the proven single-shot park: each
/// iteration parks until `lastActivity + windowNs`; if activity advanced during
/// the park, the next target moves forward and we park again; if it didn't, the
/// window has elapsed and we return (trip). Cancellation surfaces as
/// `Task.isCancelled` after the inner park returns, which exits the loop.
@Sendable
private func _parkUntilInactiveOrCancel(windowNs: UInt64, activityProbe: @Sendable () -> UInt64) async {
    let stopwatch = _ServedStopwatch()
    while !Task.isCancelled {
        // The window is served time (`ServedTime.swift`): the machine must have given the test
        // its turns, and the test done nothing with them.
        let quietNs = stopwatch.quietNs(lastActivity: activityProbe())
        if quietNs >= windowNs {
            return   // a full window with no fresh activity → trip
        }
        let now = monotonicNanoseconds()
        // Look several times per window: a running job's CPU use shows only as a difference
        // between two looks (`watchdogActivityNs`).
        await _parkUntilDeadlineOrCancel(deadlineNs: now &+ max(min(windowNs &- quietNs, windowNs / 6), 1_000_000))
    }
}

/// Park until `ns` of served time have passed, the real deadline, or cancellation.
@Sendable
private func _parkUntilServedOrCancel(ns: UInt64, realDeadlineNs: UInt64) async {
    let stopwatch = _ServedStopwatch()
    while !Task.isCancelled {
        let now = monotonicNanoseconds(), elapsed = stopwatch.elapsedNs
        if elapsed >= ns || now >= realDeadlineNs { return }
        await _parkUntilDeadlineOrCancel(deadlineNs: min(realDeadlineNs, now &+ max(ns &- elapsed, _ServedTime.intervalNs)))
    }
}
#else
@Sendable
private func _parkUntilServedOrCancel(ns: UInt64, realDeadlineNs: UInt64) async {
    await _parkUntilDeadlineOrCancel(deadlineNs: realDeadlineNs)
}

@Sendable
private func _parkUntilDeadlineOrCancel(deadlineNs: UInt64) async {
    // Fallback for platforms without Dispatch (WASM): cooperative-pool
    // Task.sleep. WASM tests don't run the parallel-saturation scenarios
    // that motivated the GCD-backed timer.
    let now = monotonicNanoseconds()
    let delayNs = deadlineNs > now ? deadlineNs - now : 0
    try? await Task.sleep(nanoseconds: delayNs)
}

@Sendable
private func _parkUntilInactiveOrCancel(windowNs: UInt64, activityProbe: @Sendable () -> UInt64) async {
    // WASM never installs a per-test executor (`_makeTestExecutorBox` returns
    // nil without Dispatch), so this is never actually called; provided only so
    // the shared `_withTestTimeout` compiles. Behaves like the absolute cap.
    while !Task.isCancelled {
        let target = activityProbe() &+ windowNs
        let now = monotonicNanoseconds()
        if now >= target { return }
        try? await Task.sleep(nanoseconds: target - now)
    }
}
#endif

#else
extension ModelTestingTrait: TestTrait, SuiteTrait {
    public var isRecursive: Bool { true }

    public func prepare(for test: Test) async throws {
        // On Swift 6.0 TestScoping.provideScope is not available.
        // The trait is registered but cannot wrap the test body.
        // Users should use withModelTesting { } for exhaustion checking on Swift 6.0.
    }
}
#endif

extension Trait where Self == ModelTestingTrait {
    /// Activates model testing infrastructure for the test function or suite.
    ///
    /// When applied to a `@Test` or `@Suite`, calling `withAnchor()` inside the test body
    /// automatically connects the model to the testing infrastructure. Use the global
    /// `expect { }` function for exhaustive assertions:
    ///
    /// ```swift
    /// @Test(.modelTesting) func example() async {
    ///     let model = CounterModel().withAnchor()
    ///     model.incrementTapped()
    ///     await expect { model.count == 1 }
    /// }
    /// ```
    ///
    /// Pass an `Exhaustivity` (from `Exhaustivity.adding(_:)` / `.removing(_:)`) as the
    /// first argument to compose with the enclosing scope's exhaustivity:
    ///
    /// ```swift
    /// @Suite(.modelTesting(exhaustivity: .removing(.events)))   // → .full − .events
    /// struct MyTests {
    ///     @Test(.modelTesting(exhaustivity: .removing(.tasks))) // → (.full − .events) − .tasks
    ///     func example() async { }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - modifier: An `Exhaustivity` to apply relative to the enclosing scope.
    ///   - dependencies: A closure to override dependencies for the model.
    ///   - excluding: Properties whose writes exhaustivity must not report in this scope:
    ///     `\SomeModel.property` (on every instance of that model type) or a storage key such as
    ///     `\EnvironmentKeys.widthPerTime`. Innermost scope wins; see the Testing guide.
    ///   - including: Properties whose writes exhaustivity must report in this scope, even
    ///     when `@ModelExcluded`, a storage key's `excluded:` or an enclosing `excluding:` says otherwise.
    ///   - diagnostics: Extra reports to turn on, recorded as warnings that never fail the
    ///     test, such as `.skippedAssertions` or `.settleDiscards`. Added to the enclosing scope's.
    @available(*, deprecated, renamed: "modelTesting(exhaustivity:dependencies:excluding:including:diagnostics:)", message: "Pass the exhaustivity with its label: .modelTesting(exhaustivity: .off)")
    public static func modelTesting(
        _ modifier: Exhaustivity,
        dependencies: @escaping @Sendable (inout ModelDependencies) -> Void = { _ in },
        excluding: (AnyKeyPath & Sendable)...,
        including: (AnyKeyPath & Sendable)...,
        diagnostics: ModelTestingDiagnostics = []
    ) -> Self {
        Self(modifier: modifier, dependencies: dependencies, excluding: excluding, including: including, diagnostics: diagnostics)
    }

    /// Activates model testing infrastructure for the test function or suite.
    ///
    /// When applied to a `@Test` or `@Suite`, calling `withAnchor()` inside the test body
    /// automatically connects the model to the testing infrastructure. Use the global
    /// `expect { }` function for exhaustive assertions:
    ///
    /// ```swift
    /// @Test(.modelTesting) func example() async {
    ///     let model = CounterModel().withAnchor()
    ///     model.incrementTapped()
    ///     await expect { model.count == 1 }
    /// }
    /// ```
    ///
    /// Apply to a base suite to share the setting across all tests:
    ///
    /// ```swift
    /// @Suite(.modelTesting) struct MyTests {
    ///     @Test func increment() async {
    ///         let model = CounterModel().withAnchor()
    ///         model.incrementTapped()
    ///         await expect { model.count == 1 }
    ///     }
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - exhaustivity: Exhaustivity modifier to apply. Defaults to `.inherited` — the
    ///     enclosing scope's exhaustivity, or `.full` when there is no enclosing scope. Pass
    ///     an absolute preset (`.off`, `.full`, `.state`) to override the inherited value, or
    ///     a relative modifier (`.removing(.events)`) to compose with it.
    ///   - dependencies: A closure to override dependencies for the model.
    ///   - excluding: Properties whose writes exhaustivity must not report in this scope:
    ///     `\SomeModel.property` (on every instance of that model type) or a storage key such as
    ///     `\EnvironmentKeys.widthPerTime`. Innermost scope wins; see the Testing guide.
    ///   - including: Properties whose writes exhaustivity must report in this scope, even
    ///     when `@ModelExcluded`, a storage key's `excluded:` or an enclosing `excluding:` says otherwise.
    ///   - diagnostics: Extra reports to turn on, recorded as warnings that never fail the
    ///     test, such as `.skippedAssertions` or `.settleDiscards`. Added to the enclosing scope's.
    public static func modelTesting(
        exhaustivity: Exhaustivity = .inherited,
        dependencies: @escaping @Sendable (inout ModelDependencies) -> Void = { _ in },
        excluding: (AnyKeyPath & Sendable)...,
        including: (AnyKeyPath & Sendable)...,
        diagnostics: ModelTestingDiagnostics = []
    ) -> Self {
        Self(modifier: exhaustivity, dependencies: dependencies, excluding: excluding, including: including, diagnostics: diagnostics)
    }

    /// Activates model testing infrastructure with default settings.
    ///
    /// Exhaustivity is `.inherited`: the enclosing scope's, or `.full` when there is none.
    public static var modelTesting: Self {
        Self(modifier: .inherited, dependencies: { _ in })
    }
}

#endif
