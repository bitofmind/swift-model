import Foundation
import CustomDump

/// Exhaustivity audit: measures what exhaustive testing would report for a test suite
/// without changing a single test outcome. It is the testing counterpart of
/// `OwnershipAudit`.
///
/// It is the `.exhaustivityAudit` diagnostic: turn it on for a whole process with
/// `SWIFT_MODEL_DIAGNOSTICS=exhaustivityAudit`, or for a scope with
/// `.modelTesting(diagnostics: .exhaustivityAudit)`. Findings go to standard error, or with
/// `SWIFT_MODEL_DIAGNOSTICS_LOG=<path>` to a file, one JSON line each, so the runs of several
/// test processes can be collected in one place. `scripts/exhaustivity-audit-summary` reads
/// such logs. The 1.8 variables still work: `SWIFT_MODEL_EXHAUSTIVITY=audit` turns it on,
/// and `SWIFT_MODEL_EXHAUSTIVITY_LOG=<path>` turns it on and sets its log.
///
/// Wherever an exhaustion check runs (after a passing `expect`, at the end of the test) and
/// wherever `settle` resets without checking, the audit computes what `.full` minus
/// `.tasks` exhaustivity would report, whatever exhaustivity the test is configured with,
/// and logs one line per finding. It only observes: it never reports an issue, and the
/// configured exhaustivity's own tracking is untouched. The audit keeps its own bounded
/// record of the writes (`Shadow`), independent of the one the configured exhaustivity
/// keeps (which keeps only the latest write for an area it does not check).
///
/// Internal tests turn it on per task with `ExhaustivityAudit.testConfiguration`.
enum ExhaustivityAudit {
    struct Configuration: Sendable {
        /// Where the JSON lines go; standard error when nil.
        var logPath: String?
    }

    struct TestInfo: Sendable {
        var id: String
        var suite: String
        static let unknown = TestInfo(id: "unknown", suite: "unknown")
    }

    /// The phase of a test a finding was written in.
    enum Epoch: String, Sendable {
        /// Written synchronously during `withAnchor` / `onActivate`, or by a task started
        /// there, until the first `expect` or `settle` has finished.
        case activation
        /// After activation, before the first `expect` or `settle`.
        case preAssert = "pre_assert"
        /// After the first `expect` or `settle`.
        case test
        /// During the harness teardown at the end of the test (cancelling tasks, removing
        /// the models). Not part of what a test did.
        case teardown
    }

    /// Which model's activation caused a write: the model whose `onActivate()` (or a task or
    /// observer started there) was running when the write happened. Nil for a write the test
    /// itself made.
    struct Origin: Sendable {
        enum Kind: String, Sendable {
            /// The activation that anchoring the test's root model set off, including the
            /// models it activated and models activated by tasks it started.
            case root = "root_activation"
            /// A model activated later, because the test added it to the hierarchy.
            case added = "added_activation"
        }
        var kind: Kind
        /// The type of the model being activated.
        var model: String
    }

    enum Site: String, Sendable {
        case afterExpect = "after_expect"
        case endOfTest = "end_of_test"
        case settleDiscard = "settle_discard"
    }

    /// Where the audit writes when a test's diagnostics turn it on.
    private static let diagnosticsConfiguration = Configuration(logPath: _DiagnosticBits.auditLogPath)

    /// Overrides the environment for the code run inside `withValue`, so tests can turn the
    /// audit on (with their own log path) without touching the process environment. Read
    /// once, when a `TestAccess` is created.
    @TaskLocal static var testConfiguration: Configuration?

    /// True inside the synchronous activation of a test's root model and in the tasks it
    /// starts (a task inherits task-locals), which is how their writes are told apart.
    @TaskLocal static var inActivation = false

    /// The activation running in this task, or in the task that started it (see `Origin`).
    /// Only set while an audit is on.
    @TaskLocal static var activationOrigin: Origin?

    /// The running test, set by the `.modelTesting` trait.
    @TaskLocal static var currentTest: TestInfo?

    /// True when the environment turns the audit on for every test in the process.
    static let isEnabledByEnvironment = _DiagnosticBits.environment.contains(.exhaustivityAudit)

    /// The shadow recorder for a new `TestAccess` with `diagnostics`, or nil (the usual case)
    /// when the audit is off.
    static func makeShadow(diagnostics: _DiagnosticBits) -> Shadow? {
        guard let configuration = testConfiguration ?? (diagnostics.contains(.exhaustivityAudit) ? diagnosticsConfiguration : nil) else { return nil }
        if !isEnabledByEnvironment { testShadowCreated.setValue(true) }
        return Shadow(configuration: configuration, test: currentTest ?? .unknown)
    }

    /// Runs `body` marked as activation (see `inActivation`) when the audit is on.
    static func duringActivation<T>(_ shadow: Shadow?, _ body: () -> T) -> T {
        guard shadow != nil else { return body() }
        return $inActivation.withValue(true, operation: body)
    }

    /// Set once a test turns the audit on without the environment (`testConfiguration` or a
    /// scope's diagnostics); never cleared.
    private static let testShadowCreated = LockedValue(false)

    /// Whether an audit may be recording in this process. Checked once per model activation:
    /// a run without the audit pays a lock read and nothing else.
    static var mayBeActive: Bool { isEnabledByEnvironment || testShadowCreated.value }

    /// Runs a model's own activation (`modelType`'s `onActivate()` and the setup around it),
    /// marked with its `Origin` when an audit may be on. Tasks and observers started inside
    /// inherit the mark, so their writes are attributed to this activation too.
    static func activating<T>(_ modelType: @autoclosure () -> String, _ body: () -> T) -> T {
        guard mayBeActive else { return body() }
        let origin = Origin(kind: inActivation ? .root : .added, model: modelType())
        return $activationOrigin.withValue(origin, operation: body)
    }

    static func summarize(_ text: String, limit: Int = 160) -> String {
        let flat = text.split(whereSeparator: { $0.isNewline }).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
        return flat.count <= limit ? flat : String(flat.prefix(limit - 1)) + "…"
    }

    static func categoryName(_ area: _ExhaustivityBits) -> String {
        switch area {
        case .state: return "state"
        case .events: return "event"
        case .probes: return "probe"
        case .local: return "local"
        case .environment: return "environment"
        case .preference: return "preference"
        default: return "other"
        }
    }

    static func dump(_ value: Any) -> String {
        String(customDumping: value)
    }

    /// Where a context sits: type names from the root down, and its depth below the root.
    struct ContextInfo: Sendable {
        var chain: String
        var depth: Int
        /// The context itself, then its ancestors up to the root, as opaque ids. Used to tell
        /// whether a finding sits on, or below, a model the test asserted on.
        var lineage: [Int] = []
    }

    static func id(_ context: AnyContext) -> Int { ObjectIdentifier(context).hashValue }

    /// Most writes the audit keeps per path between two checks.
    static let queueCap = 200

    private static let written = LockedValue<Set<String>>([])

    /// Appends one JSON line, unless the same finding was already written for this log
    /// (the dedupe ignores `site` and `configured`, so a finding is logged where it was
    /// first seen).
    static func write(_ record: [String: Any], to configuration: Configuration) {
        var keyed = record
        // A finding is the same finding wherever it is seen: these describe the check, not the write.
        keyed["site"] = nil
        keyed["configured"] = nil
        keyed["scope"] = nil
        guard let key = try? JSONSerialization.data(withJSONObject: keyed, options: [.sortedKeys]),
              let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        let dedupeKey = (configuration.logPath ?? "") + "\0" + String(decoding: key, as: UTF8.self)
        let isNew = written.withValueInPlace { $0.insert(dedupeKey).inserted }
        guard isNew else { return }
        var line = data
        line.append(0x0A)
        if let path = configuration.logPath {
            written.withValueInPlace { _ in // serialize file appends
                if let file = fopen(path, "a") {
                    fputs(String(decoding: line, as: UTF8.self), file)
                    fclose(file)
                }
            }
        } else {
            FileHandle.standardError.write(Data("SwiftModel exhaustivity audit: ".utf8) + line)
        }
    }

    /// The audit's own record of one `TestAccess`: every unasserted write since the last
    /// check or reset, kept whether or not the configured exhaustivity keeps it.
    /// Everything is guarded by its own lock, which is a leaf: it never calls out while held.
    final class Shadow: @unchecked Sendable {
        struct Entry {
            var category: String
            var area: _ExhaustivityBits
            var model: String
            var property: String
            var info: ContextInfo
            var isDependency: Bool
            var epoch: Epoch
            /// The activation that caused this write; nil when the test made it.
            var origin: Origin? = ExhaustivityAudit.activationOrigin
            /// The value before this write; nil when unknown (storage paths).
            var from: Any?
            var to: Any
            var transactionID: UInt
            /// What kept this write out of exhaustivity (`@ModelExcluded` / storage `excluded:` /
            /// a test-side `excluding:`): logged, but never reported. Nil when it is reportable.
            var excluded: ExhaustivityExclusionSource? = nil
        }

        enum Source { case updates, metadata, preference }

        let configuration: Configuration
        let test: TestInfo
        private let lock = NSLock()
        private var activationDone = false
        private var asserted = false
        private var firstAssertDone = false
        private var tearingDown = false
        private var updates: [AnyKeyPath: [Entry]] = [:]
        private var metadataUpdates: [AnyHashable: Entry] = [:]
        private var preferenceUpdates: [AnyHashable: Entry] = [:]
        private var probeCallEpochs: [ObjectIdentifier: [Epoch]] = [:]
        /// Contexts the test has asserted on so far: a predicate of `expect` / `require` /
        /// `settle` read one of their data properties (reading a child model or a container
        /// of models only navigates, so it does not count).
        private var assertedContexts: Set<Int> = []

        init(configuration: Configuration, test: TestInfo) {
            self.configuration = configuration
            self.test = test
            // One marker per test, so a summary knows how many tests it saw, with or without findings.
            ExhaustivityAudit.write(["kind": "test", "test": test.id, "suite": test.suite], to: configuration)
        }

        // MARK: Phase

        /// The synchronous activation in `TestAccess.init` is over.
        func finishActivation() { lock.withLock { activationDone = true } }

        /// The test's first `expect` or `settle` started.
        func noteAsserted() { lock.withLock { asserted = true } }

        /// The test's first `expect` or `settle` finished.
        func noteAssertDone() { lock.withLock { firstAssertDone = true } }

        /// The harness teardown started; later writes are not the test's own.
        func beginTeardown() { lock.withLock { tearingDown = true } }

        /// Call with the lock held.
        private func currentEpoch() -> Epoch {
            if tearingDown { return .teardown }
            if !activationDone { return .activation }
            // A task started in activation keeps counting as activation until the test's first
            // `expect` or `settle` has finished: that call is what waits for those tasks.
            if ExhaustivityAudit.inActivation { return firstAssertDone ? .test : .activation }
            return asserted ? .test : .preAssert
        }

        func currentEpochValue() -> Epoch { lock.withLock { currentEpoch() } }

        // MARK: Scope

        /// A predicate read a data property of `context`.
        func noteAssertedRead(_ context: AnyContext) {
            let id = ExhaustivityAudit.id(context)
            lock.withLock { _ = assertedContexts.insert(id) }
        }

        /// Where a finding sits relative to the models asserted on so far: `asserted` (on one),
        /// `below_asserted` (on a descendant of one), `outside`, or `none_asserted` when the
        /// test has not asserted on any model yet.
        private func scope(of lineage: [Int]) -> String {
            lock.withLock {
                if assertedContexts.isEmpty { return "none_asserted" }
                guard let first = lineage.first else { return "outside" }
                if assertedContexts.contains(first) { return "asserted" }
                return lineage.dropFirst().contains(where: assertedContexts.contains) ? "below_asserted" : "outside"
            }
        }

        /// Logs the contexts the test asserted on, once, at the end of the test, so a summary can
        /// also scope by what the whole test asserted rather than what it had asserted so far.
        func emitAssertedContexts() {
            let ids = lock.withLock { assertedContexts.sorted() }
            ExhaustivityAudit.write(["kind": "asserted", "test": test.id, "suite": test.suite, "contexts": ids], to: configuration)
        }

        // MARK: Recording

        func describe(_ context: AnyContext) -> ContextInfo {
            var names: [String] = []
            var lineage: [Int] = []
            var current: AnyContext? = context
            while let c = current, names.count < 64 {
                names.append(c.typeDescription)
                lineage.append(ExhaustivityAudit.id(c))
                current = c.parents.first
            }
            return ContextInfo(chain: names.reversed().joined(separator: ">"), depth: names.count - 1, lineage: lineage)
        }

        func recordWrite(path: AnyKeyPath, area: _ExhaustivityBits, model: String, property: String, info: ContextInfo, excluded: ExhaustivityExclusionSource? = nil, original: @autoclosure () -> Any?, value: Any, transactionID: UInt) {
            lock.withLock {
                var entry = Entry(
                    category: ExhaustivityAudit.categoryName(area), area: area, model: model, property: property,
                    info: info, isDependency: false, epoch: currentEpoch(),
                    from: nil, to: value, transactionID: transactionID, excluded: excluded
                )
                guard var queue = updates[path], let last = queue.last else {
                    entry.from = original()
                    updates[path] = [entry]
                    return
                }
                if (transactionID != 0 && last.transactionID == transactionID) || queue.count >= ExhaustivityAudit.queueCap {
                    // A transaction is one write; a full queue keeps its baseline and its latest write.
                    entry.from = last.from
                    entry.epoch = last.epoch
                    entry.origin = last.origin
                    queue[queue.count - 1] = entry
                } else {
                    entry.from = last.to
                    queue.append(entry)
                }
                updates[path] = queue
            }
        }

        func recordDependency(key: AnyHashable, area: _ExhaustivityBits, model: String, property: String, info: ContextInfo, excluded: ExhaustivityExclusionSource? = nil, value: Any) {
            lock.withLock {
                let entry = Entry(
                    category: ExhaustivityAudit.categoryName(area), area: area, model: model, property: property,
                    info: info, isDependency: true, epoch: currentEpoch(), from: nil, to: value, transactionID: 0, excluded: excluded
                )
                if area == .preference {
                    preferenceUpdates[key] = entry
                } else {
                    metadataUpdates[key] = entry
                }
            }
        }

        /// Mirrors the configured exhaustivity consuming an asserted path: `all` clears it
        /// (the usual case), otherwise only the oldest write goes.
        func consume(path: AnyKeyPath, all: Bool) {
            lock.withLock {
                guard var queue = updates[path] else { return }
                if all || queue.count <= 1 {
                    updates[path] = nil
                } else {
                    queue.removeFirst()
                    updates[path] = queue
                }
            }
        }

        func consumeDependency(key: AnyHashable, preference: Bool) {
            lock.withLock {
                if preference { preferenceUpdates[key] = nil } else { metadataUpdates[key] = nil }
            }
        }

        func probeCalled(_ probe: TestProbe) {
            lock.withLock {
                var epochs = probeCallEpochs[ObjectIdentifier(probe)] ?? []
                epochs.append(currentEpoch())
                if epochs.count > ExhaustivityAudit.queueCap { epochs.removeFirst() }
                probeCallEpochs[ObjectIdentifier(probe)] = epochs
            }
        }

        func probeReset(_ probe: TestProbe) {
            lock.withLock { probeCallEpochs[ObjectIdentifier(probe)] = nil }
        }

        /// The epochs of the `count` newest calls of `probe`. Consumed calls are not tracked,
        /// so this assumes the oldest were the ones consumed.
        func epochs(for probe: TestProbe, count: Int) -> [Epoch] {
            lock.withLock {
                let known = Array((probeCallEpochs[ObjectIdentifier(probe)] ?? []).suffix(count))
                return Array(repeating: currentEpoch(), count: count - known.count) + known
            }
        }

        // MARK: Reporting

        /// Logs and removes what the check or reset at `site` would have dropped. Returns
        /// whether a state finding was logged.
        @discardableResult
        func drain(_ sources: Set<Source>, site: Site, exhaustivity: _ExhaustivityBits) -> Bool {
            let (queues, metadata, preference): ([[Entry]], [Entry], [Entry]) = lock.withLock {
                defer {
                    if sources.contains(.updates) { updates.removeAll() }
                    if sources.contains(.metadata) { metadataUpdates.removeAll() }
                    if sources.contains(.preference) { preferenceUpdates.removeAll() }
                }
                return (
                    sources.contains(.updates) ? Array(updates.values) : [],
                    sources.contains(.metadata) ? Array(metadataUpdates.values) : [],
                    sources.contains(.preference) ? Array(preferenceUpdates.values) : []
                )
            }
            var loggedState = false
            for queue in queues {
                guard let first = queue.first, let last = queue.last else { continue }
                let baseline = first.from.map { ExhaustivityAudit.dump($0) }
                let equal = baseline != nil && baseline == ExhaustivityAudit.dump(last.to)
                for entry in queue {
                    if entry.area == .state { loggedState = true }
                    let change = entry.from.map { "\(ExhaustivityAudit.dump($0)) → \(ExhaustivityAudit.dump(entry.to))" } ?? "== \(ExhaustivityAudit.dump(entry.to))"
                    log(entry, change: change, equal: equal, site: site, exhaustivity: exhaustivity)
                }
            }
            for entry in metadata + preference {
                log(entry, change: "== \(ExhaustivityAudit.dump(entry.to))", equal: false, site: site, exhaustivity: exhaustivity)
            }
            return loggedState
        }

        private func log(_ entry: Entry, change: String, equal: Bool, site: Site, exhaustivity: _ExhaustivityBits) {
            emit(
                category: entry.category, model: entry.model, property: entry.property, chain: entry.info.chain,
                depth: entry.info.depth, lineage: entry.info.lineage, isDependency: entry.isDependency, site: site,
                configured: site != .settleDiscard && exhaustivity.contains(entry.area),
                epoch: entry.epoch, origin: entry.origin, equal: equal, change: change, excluded: entry.excluded
            )
        }

        func emit(category: String, model: String, property: String, chain: String, depth: Int, lineage: [Int] = [], isDependency: Bool, site: Site, configured: Bool, epoch: Epoch, origin: Origin? = nil, equal: Bool, change: String, excluded: ExhaustivityExclusionSource? = nil) {
            ExhaustivityAudit.write([
                "test": test.id,
                "suite": test.suite,
                "category": category,
                "model": model,
                "property": property,
                "path": chain.isEmpty ? property : "\(chain).\(property)",
                "depth": depth,
                "dependency": isDependency,
                "site": site.rawValue,
                "configured": configured,
                "epoch": epoch.rawValue,
                "origin": origin?.kind.rawValue ?? NSNull(),
                "activated": origin?.model ?? NSNull(),
                "equal": equal,
                "excluded": excluded?.rawValue ?? NSNull(),
                "scope": scope(of: lineage),
                "lineage": lineage,
                "change": ExhaustivityAudit.summarize(change)
            ], to: configuration)
        }
    }
}

extension TestAccess {
    /// Logs what `.full` minus `.tasks` would report at an exhaustion check. Call before the
    /// check resets its baselines. Never reports an issue.
    func auditCheck(site: ExhaustivityAudit.Site) {
        guard let audit = auditShadow else { return }
        let (exhaustivity, events, probes) = lock { (self.exhaustivity, self.events, self.probes) }
        auditEvents(events, site: site, exhaustivity: exhaustivity)
        auditProbes(probes, site: site, exhaustivity: exhaustivity)
        let loggedState = audit.drain([.updates, .metadata, .preference], site: site, exhaustivity: exhaustivity)
        // A state difference no recorded write explains (the configured check's structural
        // diff finds it) is only looked for at the end, because the diff is costly.
        if site == .endOfTest { audit.emitAssertedContexts() }
        if site == .endOfTest, !loggedState {
            let snapshots = lock { (frozenCopy(expectedState), frozenCopy(lastState)) }
            let diff = threadLocals.withValue(true, at: \.includeChildrenInMirror) {
                diffMessage(expected: snapshots.0, actual: snapshots.1, title: "State not exhausted")
            }
            if let diff, !diff.contains("Not equal but no difference detected") {
                let root = String(describing: Root.self)
                audit.emit(
                    category: "state", model: root, property: "<structural-diff>", chain: root, depth: 0,
                    isDependency: false, site: site, configured: exhaustivity.contains(.state),
                    epoch: audit.currentEpochValue(), equal: false, change: diff
                )
            }
        }
    }

    /// Logs what a settle's reset is about to discard. Call before `_applyResetting` clears it.
    func auditSettle(resetting bits: _ExhaustivityBits) {
        guard let audit = auditShadow else { return }
        let (exhaustivity, events, probes) = lock { (self.exhaustivity, self.events, self.probes) }
        if bits.contains(.events) { auditEvents(events, site: .settleDiscard, exhaustivity: exhaustivity) }
        if bits.contains(.probes) {
            auditProbes(probes, site: .settleDiscard, exhaustivity: exhaustivity)
            for probe in probes { audit.probeReset(probe) }
        }
        var sources: Set<ExhaustivityAudit.Shadow.Source> = []
        if bits.contains(.state) { sources.insert(.updates) }
        if bits.contains(.local) { sources.insert(.metadata) }
        if bits.contains(.environment) || bits.contains(.preference) { sources.insert(.preference) }
        audit.drain(sources, site: .settleDiscard, exhaustivity: exhaustivity)
    }

    private func auditEvents(_ events: [Event], site: ExhaustivityAudit.Site, exhaustivity: _ExhaustivityBits) {
        guard let audit = auditShadow else { return }
        for event in events {
            let info = audit.describe(event.context)
            audit.emit(
                category: "event", model: event.context.typeDescription, property: String(describing: type(of: event.event)),
                chain: info.chain, depth: info.depth, lineage: info.lineage, isDependency: false, site: site,
                configured: site != .settleDiscard && exhaustivity.contains(.events),
                epoch: event.auditEpoch ?? .test, origin: event.auditOrigin, equal: false, change: ExhaustivityAudit.dump(event.event)
            )
        }
    }

    private func auditProbes(_ probes: [TestProbe], site: ExhaustivityAudit.Site, exhaustivity: _ExhaustivityBits) {
        guard let audit = auditShadow else { return }
        for probe in probes {
            let values = probe.values
            let epochs = audit.epochs(for: probe, count: values.count)
            for (value, epoch) in zip(values, epochs) {
                audit.emit(
                    category: "probe", model: "", property: probe.name ?? "probe", chain: "", depth: 0,
                    isDependency: false, site: site,
                    configured: site != .settleDiscard && exhaustivity.contains(.probes),
                    epoch: epoch, equal: false, change: ExhaustivityAudit.dump(value)
                )
            }
        }
    }
}
