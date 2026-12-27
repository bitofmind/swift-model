import Foundation
import Testing
@testable import SwiftModel

/// Collects the diagnostics a scope records, `.racyReads` failures included, which then don't
/// fail the test. Other failures still do.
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

@Model private struct RacyModel {
    var value = 0
    var other = 0

    func load() {
        node.task { value = 1 }
    }

    func loadSlowly() {
        node.task {
            for _ in 0..<20 { await Task.yield() }
            value = 1
        }
    }

#if canImport(Dispatch)
    /// Loads once the test opens `gate`: the task's job is running (blocked) meanwhile.
    func load(after gate: Gate) {
        node.task {
            gate.wait()
            value = 1
        }
    }
#endif

    func increment() { value += 1 }

    var isLoaded: Bool { value == 1 }

    func describe() -> String { "value: \(value)" }

    /// An action: reads `value` to decide, then writes.
    func bumpIfLoaded() { if value == 1 { other += 1 } }

    /// An action that reads `value` to decide, then only starts work: it writes nothing itself.
    func refreshIfEmpty() { if value == 0 { node.task { other = 1 } } }

    /// An action that writes first, then reads.
    func bumpThenCheck() -> Bool {
        other += 1
        return value == 1
    }

    /// Calls back into the caller's code, then writes.
    func run(_ body: () -> Void) {
        body()
        other += 1
    }
}

/// Reads its child's state and writes its own: an action across two model types.
@Model private struct RacyParent {
    var child = RacyModel()
    var seen = 0

    func noteChild() { seen = child.value }
}

#if canImport(Dispatch)
/// Its work runs from the start: the actions only wake it.
@Model private struct WakingModel {
    var value = 0
    let gate: Gate
    let wakes = AsyncStream<Void>.makeStream()

    enum Event { case wake }

    func onActivate() {
        node.forEach(wakes.stream) { _ in
            gate.wait()
            value = 1
        }
        node.forEach(node.events(matching: .wake)) { _ in
            gate.wait()
            value = 1
        }
    }

    /// Writes nothing and starts no task itself.
    func wake() { if value == 0 { wakes.continuation.yield() } }

    func sendWake() -> Bool {
        guard value == 0 else { return false }
        node.send(.wake)
        return true
    }

    /// Reads `value` for the test.
    func isWaiting() -> Bool { value == 0 }

    func run(_ body: () -> Void) { body() }
}

/// Starts work in `onActivate`, then reads the property that work writes.
@Model private struct ActivationReader {
    var value = 0
    let gate: Gate

    func onActivate() {
        node.task {
            gate.wait()
            value = 1
        }
        _ = value
    }
}
#endif

@Model private struct HandleChild: Identifiable {
    let id: Int
    var time = 0
    var relative: Int { time - 10 }
}

/// Returns the child it adds: the caller keeps a handle from before the child joined the tree.
@Model private struct HandleParent {
    var children: [HandleChild] = []

    func newChild(at time: Int) -> HandleChild {
        let child = HandleChild(id: children.count, time: time)
        children.append(child)
        return child
    }
}

private extension LocalKeys {
    var racyHover: LocalStorage<Bool> { .init(defaultValue: false) }
}

/// Keeps a flag in node-local storage, set by a task.
@Model private struct StorageReader {
    var isHovering: Bool {
        get { node.local.racyHover }
        nonmutating set { node.local.racyHover = newValue }
    }

    func hover() { node.task { isHovering = true } }
}

private func settleInHelper() async { await settle() }

/// `.racyReads` needs the per-test executor and symbol lookup: macOS 15+ (Darwin) only.
private var racyReadsSupported: Bool {
    #if canImport(Darwin)
    if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) { return true }
    #endif
    return false
}

#if canImport(Dispatch)
/// Blocks a model task until the test opens it.
private final class Gate: Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait() { semaphore.wait() }
    func open() { semaphore.signal() }
}
#endif

private func readValue(_ model: RacyModel) -> Int { model.value }

/// Runs `body` in its own model-testing scope (so the end-of-scope check is captured too)
/// and returns what was reported.
private func report(
    exhaustivity: Exhaustivity = .full,
    diagnostics: ModelTestingDiagnostics,
    _ body: @escaping @Sendable () async -> Void
) async -> DiagnosticsReporter {
    let reporter = DiagnosticsReporter()
    await _KnownIssueObserver.$current.withValue({ reporter.record($0) }) {
        await _RacyReads.$failureObserver.withValue({ reporter.record($0) }) {
            await withModelTesting(exhaustivity: exhaustivity, diagnostics: diagnostics) {
                await body()
            }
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

    // MARK: readsAfterSettle

    @Test func readsAfterSettleFlagsReadAfterSettle() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let model = RacyModel().withAnchor()
            model.load()
            await settle()
            #expect(model.value == 1)
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("RacyModel.value was read outside expect right after this settle()") })
    }

    @Test func readsAfterSettleFlagsTestHelperRead() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let model = RacyModel().withAnchor()
            model.load()
            await settle()
            #expect(readValue(model) == 1)
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("RacyModel.value") && $0.contains("readValue") })
    }

    @Test func readsAfterSettleFlagsComputedPropertyRead() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let model = RacyModel().withAnchor()
            model.load()
            await settle()
            #expect(model.isLoaded)
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("RacyModel.value") })
    }

    @Test func readsAfterSettleFlagsModelMethodQuery() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let model = RacyModel().withAnchor()
            model.load()
            await settle()
            #expect(model.describe() == "value: 1")
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("RacyModel.value") })
    }

    @Test func readsAfterSettleFlagsReadFollowedByASeparateTestWrite() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let model = RacyModel().withAnchor()
            model.load()
            await settle()
            let value = model.value
            model.other = value
            await expect { model.other == 1 }
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("RacyModel.value") })
    }

    @Test func readsAfterSettleFlagsReadThroughACreationHandle() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let parent = HandleParent().withAnchor()
            let child = parent.newChild(at: 15)
            await settle()
            #expect(child.relative == 5)
            await expect { parent.children.count == 1 }
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("HandleChild.time") })
    }

    @Test func readsAfterSettleFlagsStorageRead() async {
        let reporter = await report(exhaustivity: .off, diagnostics: .readsAfterSettle) {
            let model = StorageReader().withAnchor()
            model.hover()
            await settle()
            #expect(model.isHovering)
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("StorageReader.racyHover") })
    }

    @Test func readsAfterSettleIgnoresActionReadingBeforeItWrites() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let model = RacyModel().withAnchor()
            model.load()
            await settle()
            model.bumpIfLoaded()
            await expect { model.other == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func readsAfterSettleIgnoresActionAcrossModelTypes() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let parent = RacyParent().withAnchor()
            parent.child.load()
            await settle()
            parent.noteChild()
            await expect { parent.seen == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func readsAfterSettleIgnoresCallbackFromAnAction() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let model = RacyModel().withAnchor()
            model.load()
            await settle()
            model.run { _ = model.value }
            await expect { model.other == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func readsAfterSettleIgnoresSettleInAHelper() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let model = RacyModel().withAnchor()
            model.load()
            await settleInHelper()
            #expect(model.value == 1)
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func readsAfterSettleIgnoresTestWriteAfterSettle() async {
        let reporter = await report(diagnostics: .readsAfterSettle) {
            let model = RacyModel().withAnchor()
            model.load()
            await settle()
            model.increment()
            #expect(model.value == 2)
            await expect { model.value == 2 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func readsAfterSettleIsOffByDefault() async {
        guard !_DiagnosticBits.environment.contains(.readsAfterSettle) else { return }
        let reporter = await report(diagnostics: []) {
            let model = RacyModel().withAnchor()
            model.load()
            await settle()
            #expect(model.value == 1)
        }
        #expect(reporter.known.isEmpty)
    }

    // MARK: racyReads

#if canImport(Dispatch)
    @Test func racyReadsFlagsReadThatTheModelChangedAfterwards() async {
        let reporter = await report(diagnostics: .racyReads) {
            let model = RacyModel().withAnchor()
            let gate = Gate()
            model.load(after: gate)
            _ = model.value
            gate.open()
            await expect { model.value == 1 }
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("RacyModel.value was read outside expect") && $0.contains("still had work running") })
    }

    @Test func racyReadsIsOnByDefault() async {
        guard _DiagnosticBits.environment.contains(.racyReads) else { return }
        let reporter = await report(diagnostics: []) {
            let model = RacyModel().withAnchor()
            let gate = Gate()
            model.load(after: gate)
            _ = model.value
            gate.open()
            await expect { model.value == 1 }
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("still had work running") })
    }

    @Test func racyReadsFlagsModelMethodQuery() async {
        let reporter = await report(diagnostics: .racyReads) {
            let model = RacyModel().withAnchor()
            let gate = Gate()
            model.load(after: gate)
            _ = model.describe()
            gate.open()
            await expect { model.value == 1 }
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("RacyModel.value") && $0.contains("still had work running") })
    }

    @Test func racyReadsIgnoresActionReadingAfterItsWrite() async {
        let reporter = await report(diagnostics: .racyReads) {
            let model = RacyModel().withAnchor()
            let gate = Gate()
            model.load(after: gate)
            _ = model.bumpThenCheck()
            gate.open()
            await expect { model.value == 1 && model.other == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func racyReadsIgnoresActionReadingBeforeStartingWork() async {
        let reporter = await report(diagnostics: .racyReads) {
            let model = RacyModel().withAnchor()
            let gate = Gate()
            model.load(after: gate)
            model.refreshIfEmpty()
            gate.open()
            await expect { model.value == 1 && model.other == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func racyReadsIgnoresActionReadingBeforeWakingRunningWork() async {
        let reporter = await report(diagnostics: .racyReads) {
            let gate = Gate()
            let model = WakingModel(gate: gate).withAnchor()
            model.wakes.continuation.yield()
            model.wake()
            gate.open()
            gate.open()
            await expect { model.value == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func racyReadsIgnoresActionReadingBeforeSendingAnEvent() async {
        let reporter = await report(diagnostics: .racyReads) {
            let gate = Gate()
            let model = WakingModel(gate: gate).withAnchor()
            model.wakes.continuation.yield()
            _ = model.sendWake()
            gate.open()
            gate.open()
            await expect { model.value == 1 && model.didSend(.wake) }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func racyReadsFlagsQueriesOfRunningWork() async {
        let reporter = await report(diagnostics: .racyReads) {
            let gate = Gate()
            let model = WakingModel(gate: gate).withAnchor()
            model.wakes.continuation.yield()
            _ = model.isWaiting()
            gate.open()
            await expect { model.value == 1 }
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("WakingModel.value was read outside expect") })
    }

    /// The method returns nothing, but the closure it calls is the test's.
    @Test func racyReadsFlagsATestClosureCalledByTheModel() async {
        let reporter = await report(diagnostics: .racyReads) {
            let gate = Gate()
            let model = WakingModel(gate: gate).withAnchor()
            model.wakes.continuation.yield()
            model.run { _ = model.value }
            gate.open()
            await expect { model.value == 1 }
        }
        guard racyReadsSupported else { return }
        #expect(reporter.known.contains { $0.contains("WakingModel.value was read outside expect") })
    }

    /// A wait reads until its condition holds: the value it sees first can't mislead the test.
    /// The condition opens the gate after its first read, so the work always changes the value
    /// after that read.
    @Test func racyReadsIgnoresWaits() async {
        let polling = await report(diagnostics: .racyReads) {
            let model = RacyModel().withAnchor()
            let gate = Gate()
            let isLoaded = { @Sendable in defer { gate.open() }; return model.value == 1 }
            model.load(after: gate)
            try? await waitUntil(isLoaded())
            await expect { model.value == 1 }
        }
        #expect(polling.known.isEmpty)

        let observing = await report(diagnostics: .racyReads) {
            let model = RacyModel().withAnchor()
            let gate = Gate()
            model.load(after: gate)
            try? await waitUntil { defer { gate.open() }; return model.value == 1 }
            await expect { model.value == 1 }
        }
        #expect(observing.known.isEmpty)

        let value = await report(diagnostics: .racyReads) {
            let model = RacyModel().withAnchor()
            let gate = Gate()
            model.load(after: gate)
            _ = try? await waitFor { defer { gate.open() }; return model.value == 1 ? model.value : nil }
            await expect { model.value == 1 }
        }
        #expect(value.known.isEmpty)
    }

    @Test func racyReadsFailsTheTest() async {
        guard racyReadsSupported else { return }
        await withKnownIssue {
            await withModelTesting(diagnostics: .racyReads) {
                let model = RacyModel().withAnchor()
                let gate = Gate()
                model.load(after: gate)
                _ = model.value
                gate.open()
                await expect { model.value == 1 }
            }
        } matching: { issue in
            issue.severity == .error && issue.description.contains("RacyModel.value was read outside expect")
        }
    }

    @Test func racyReadsIgnoresReadsInOnActivate() async {
        let reporter = await report(diagnostics: .racyReads) {
            let gate = Gate()
            let model = ActivationReader(gate: gate).withAnchor()
            gate.open()
            await expect { model.value == 1 }
        }
        #expect(reporter.known.isEmpty)
    }
#endif

    @Test func racyReadsIgnoresReadAfterSynchronousWrite() async {
        let reporter = await report(diagnostics: .all.removing([.skippedAssertions, .settleDiscards])) {
            let model = RacyModel().withAnchor()
            model.increment()
            #expect(model.value == 1)
            await expect { model.value == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func racyReadsIgnoresReadsInsidePredicates() async {
        let reporter = await report(diagnostics: [.racyReads, .readsAfterSettle]) {
            let model = RacyModel().withAnchor()
            model.loadSlowly()
            await expect { model.value == 1 }
            await settle { model.value == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func racyReadsIgnoresRequire() async throws {
        let reporter = await report(diagnostics: [.racyReads, .readsAfterSettle]) {
            let model = RacyModel().withAnchor()
            model.loadSlowly()
            let value = try? await require(model.value == 1 ? model.value : nil)
            #expect(value == 1)
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func racyReadsIgnoresInFlightReadsOfUntouchedProperties() async {
        let reporter = await report(diagnostics: .racyReads) {
            let model = RacyModel().withAnchor()
            model.loadSlowly()
            #expect(model.other == 0)
            await expect { model.value == 1 }
        }
        #expect(reporter.known.isEmpty)
    }

    @Test func environmentParsing() {
        #expect(_DiagnosticBits.parse(nil) == .defaults)
        #expect(_DiagnosticBits.parse("settleDiscards") == [.racyReads, .settleDiscards])
        #expect(_DiagnosticBits.parse("-racyReads") == [])
        #expect(_DiagnosticBits.parse("none,skippedAssertions") == [.skippedAssertions])
        #expect(_DiagnosticBits.parse("all,-readsAfterSettle") == [.skippedAssertions, .settleDiscards, .racyReads])
        // The audit measures rather than reports, so `all` leaves it out.
        #expect(!_DiagnosticBits.parse("all").contains(.exhaustivityAudit))
        #expect(_DiagnosticBits.parse("exhaustivityAudit") == [.racyReads, .exhaustivityAudit])
        // The 1.8 variables add the audit before the list, so the list can still remove it.
        #expect(_DiagnosticBits.parse(nil, legacyAudit: true) == [.racyReads, .exhaustivityAudit])
        #expect(_DiagnosticBits.parse("-exhaustivityAudit", legacyAudit: true) == [.racyReads])
    }

    @Test func exhaustivityAuditDiagnosticTurnsTheAuditOn() {
        let on = ModelTester(RacyModel(), diagnostics: [.exhaustivityAudit])
        #expect(on.access.auditShadow != nil)
        if !ExhaustivityAudit.isEnabledByEnvironment {
            let off = ModelTester(RacyModel())
            #expect(off.access.auditShadow == nil)
        }
    }

    @Test func scopesChangeTheEnclosingDiagnostics() {
        let base: _DiagnosticBits = [.racyReads]
        #expect(([] as ModelTestingDiagnostics).apply(to: base) == [.racyReads])
        #expect(ModelTestingDiagnostics.settleDiscards.apply(to: base) == [.racyReads, .settleDiscards])
        #expect(ModelTestingDiagnostics.removing(.racyReads).apply(to: base) == [])
        #expect(ModelTestingDiagnostics.off.apply(to: .all) == [])
        #expect(ModelTestingDiagnostics.all.removing(.readsAfterSettle).apply(to: []) == [.skippedAssertions, .settleDiscards, .racyReads])
        #expect(([.settleDiscards, .removing(.racyReads)] as ModelTestingDiagnostics).apply(to: base) == [.settleDiscards])
        #expect(ModelTestingDiagnostics.off.adding(.skippedAssertions).apply(to: base) == [.skippedAssertions])
    }

#if canImport(Dispatch)
    @Test func racyReadsCanBeRemovedByANestedScope() async {
        let reporter = await report(diagnostics: .racyReads) {
            await withModelTesting(diagnostics: .removing(.racyReads)) {
                let model = RacyModel().withAnchor()
                let gate = Gate()
                model.load(after: gate)
                _ = model.value
                gate.open()
                await expect { model.value == 1 }
            }
        }
        #expect(reporter.known.isEmpty)
    }
#endif
}
