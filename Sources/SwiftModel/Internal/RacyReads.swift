import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(Testing) && compiler(>=6) && !os(Android)
import Testing
#endif

/// `.racyReads` and `.readsAfterSettle` diagnostics: a read of tracked model state, made by
/// the test outside an `expect` / `require` / `settle` predicate, whose value the test can't
/// rely on.
///
/// - **Changed afterwards** (`.racyReads`, on by default): a read made while the model still
///   had work in flight (a job on the test executor, a pending background or main-queue
///   update), whose property that work then wrote before the test's next assertion. The
///   test read a value that was about to change: a race. This one fails the test.
/// - **After settle** (`.readsAfterSettle`, opt-in): a read right after a `settle()` in the
///   test body, before anything else happened to the model. The model is quiet then, so the
///   value is stable; the read is a style issue: the check belongs in an `expect` predicate,
///   which also counts it for exhaustivity. A `settle()` in a helper the test calls (a setup
///   function that settles past activation) is not one.
///
/// **Who read it.** A read on the test body's task is the test's own, whatever path it took:
/// a stored property, a computed property, a model method, a closure. Two kinds of read on
/// that task are the model's instead:
/// - reads made by an action, such as `model.tapped()`, deciding what to do. A model method
///   that returns nothing is one: the test never gets the value it read. So is a synchronous
///   call that also writes the model, starts a model task or sends an event: the read and
///   the write share the call from the test, their call stacks split inside model code, a
///   member of a model type;
/// - reads by model code the framework or an awaited model method runs on the test's task
///   (`onActivate` during `withAnchor()`, the body of `await model.load()`).
///
/// Needs the per-test executor (macOS 15+) and symbol lookup (Darwin); elsewhere nothing is
/// reported.
enum _RacyReads {
    /// Reads that are part of an assertion or a wait but run outside a predicate context
    /// (`require` re-evaluating its expression to return the value, the polling `waitUntil`) are
    /// not the test's own reads.
    @TaskLocal static var inAssertion = false

    /// The function a `settle()` was called from (its `#function`), to tell a settle in a
    /// test helper from one in the test itself.
    @TaskLocal static var settleFunction: String?

    /// Lets the framework's own tests see the failures, which are then not recorded.
    @TaskLocal static var failureObserver: (@Sendable (String) -> Void)?

    #if canImport(Darwin)
    static let isSupported = true
    #else
    static let isSupported = false
    #endif
}

struct RacyReadKey: Hashable {
    let context: ObjectIdentifier
    let path: AnyKeyPath
}

struct RacyReadState {
    struct Candidate {
        /// Empty while the read is being named.
        var model = ""
        var property = ""
        /// The reading call stack, outermost frame first.
        var stack: [UInt]
        /// The read model's type, demangled, when the stack shows it.
        var modelType: String?
    }
    /// The last `settle()` in the test body that passed, until the next assertion or model
    /// write. Only set with `.readsAfterSettle`.
    var settleSite: FileAndLine?
    /// Reads made while work was in flight, since the last checkpoint.
    var inFlightReads: [RacyReadKey: Candidate] = [:]
    /// In-flight reads whose property was written afterwards by the model's own work.
    var changed: [RacyReadKey: Candidate] = [:]
    /// Reads right after a `settle()`, reported at the next checkpoint unless the same
    /// call writes the model first (an action reading its own state).
    var afterSettle: [RacyReadKey: (candidate: Candidate, site: FileAndLine)] = [:]
    /// The test body's last write's call stack. Its model type is resolved only when compared.
    var lastTestWrite: [UInt]?
    /// Dedupe keys of findings already reported in this test.
    var reported: Set<String> = []
}

extension TestAccess {
    /// Called from `willAccess` for a read outside any predicate, when a racy-read
    /// diagnostic is on.
    func _noteRacyCandidateRead<M: Model, Value>(context: Context<M>, path: WritableKeyPath<M._ModelState, Value>) {
        guard !_RacyReads.inAssertion, let exec = _racyExecutorState(), exec.isTestBody else { return }
        let afterSettle = _readsAfterSettleEnabled ? racyLock({ racyReadState.settleSite }) : nil
        let inFlight = afterSettle == nil && !(exec.isIdle() && backgroundCall.isIdle && self.context.mainCallQueue.isIdle)
        guard afterSettle != nil || inFlight else { return }

        let key = RacyReadKey(context: ObjectIdentifier(context), path: path)
        if inFlight, racyLock({ racyReadState.inFlightReads[key] != nil || racyReadState.changed[key] != nil }) { return }
        if afterSettle != nil, racyLock({ racyReadState.afterSettle[key] != nil }) { return }

        let stack = _racyCallStack()
        let testModule = _racyCurrentTest()?.module
        let storageName = threadLocals.storageName
        guard let modelType = _RacyStackClassifier.testReadModelType(stack, testModule: testModule) else { return }

        // Note the read before naming it, so a write by the model's work in the meantime is
        // still seen as coming after.
        let noted: Bool = racyLock {
            if let write = racyReadState.lastTestWrite,
               _RacyStackClassifier.isSameCall(stack, write, modelTypes: [modelType, _RacyStackClassifier.modelType(write)], testModule: testModule) {
                // An action reading after its own write.
                return false
            }
            let candidate = RacyReadState.Candidate(stack: stack, modelType: modelType)
            if inFlight {
                guard racyReadState.inFlightReads[key] == nil, racyReadState.changed[key] == nil else { return false }
                racyReadState.inFlightReads[key] = candidate
            } else if let afterSettle {
                guard racyReadState.afterSettle[key] == nil else { return false }
                racyReadState.afterSettle[key] = (candidate, afterSettle)
            }
            return true
        }
        guard noted else { return }

        let model = context.typeDescription
        let property: String = {
            if let storageName { return storageName }
            if M._ModelState.self == _EmptyModelState.self { return "?" }
            return propertyName(from: context._modelSeed, path: M._modelStateKeyPath.appending(path: path)) ?? "?"
        }()
        racyLock {
            racyReadState.inFlightReads[key]?.model = model
            racyReadState.inFlightReads[key]?.property = property
            racyReadState.changed[key]?.model = model
            racyReadState.changed[key]?.property = property
            racyReadState.afterSettle[key]?.candidate.model = model
            racyReadState.afterSettle[key]?.candidate.property = property
        }
    }

    /// Called from `didModify` when a racy-read diagnostic is on.
    func _noteRacyWrite<M: Model, Value>(context: Context<M>, path: WritableKeyPath<M._ModelState, Value>) {
        let byTestBody = _racyExecutorState()?.isTestBody ?? false
        guard byTestBody else {
            racyLock {
                // After a settle the model is quiet, so any write is the test acting again.
                racyReadState.settleSite = nil
                guard !racyReadState.inFlightReads.isEmpty else { return }
                let key = RacyReadKey(context: ObjectIdentifier(context), path: path)
                if let candidate = racyReadState.inFlightReads.removeValue(forKey: key) {
                    racyReadState.changed[key] = candidate
                }
            }
            return
        }

        let stack = _racyCallStack()
        let pendingAfterSettle: [RacyReadKey: (candidate: RacyReadState.Candidate, site: FileAndLine)] = racyLock {
            racyReadState.settleSite = nil
            // The test acted after its reads: later changes may be its own doing.
            racyReadState.inFlightReads.removeAll()
            racyReadState.lastTestWrite = stack
            return racyReadState.afterSettle
        }
        guard !pendingAfterSettle.isEmpty else { return }
        // Reads right after a settle made by the call that now writes: an action reading its
        // own state, not the test reading.
        let testModule = _racyCurrentTest()?.module
        let modelType = _RacyStackClassifier.modelType(stack)
        let actionReads = pendingAfterSettle.filter { _, entry in
            _RacyStackClassifier.isSameCall(entry.candidate.stack, stack, modelTypes: [entry.candidate.modelType, modelType], testModule: testModule)
        }
        guard !actionReads.isEmpty else { return }
        racyLock {
            for key in actionReads.keys { racyReadState.afterSettle.removeValue(forKey: key) }
        }
    }

    /// A model task was created, or an event sent. On the test body's task, reads made by the same call are an
    /// action's (`model.tapped()` reading state, then starting work that changes it), not the
    /// test querying the model, even when the action writes nothing itself.
    func _noteRacyModelWorkStarted() {
        guard let exec = _racyExecutorState(), exec.isTestBody else { return }
        // Also the reads already changed: the work an event woke can write before this runs.
        let pending: [RacyReadKey: RacyReadState.Candidate] = racyLock {
            racyReadState.inFlightReads.merging(racyReadState.changed) { read, _ in read }
        }
        let pendingAfterSettle = racyLock { racyReadState.afterSettle }
        guard !pending.isEmpty || !pendingAfterSettle.isEmpty else { return }
        let stack = _racyCallStack()
        let testModule = _racyCurrentTest()?.module
        let sameCall = { (candidate: RacyReadState.Candidate) in
            _RacyStackClassifier.isSameCall(candidate.stack, stack, modelTypes: [candidate.modelType], testModule: testModule)
        }
        let actionReads = pending.filter { sameCall($0.value) }.map(\.key)
        let actionReadsAfterSettle = pendingAfterSettle.filter { sameCall($0.value.candidate) }.map(\.key)
        guard !actionReads.isEmpty || !actionReadsAfterSettle.isEmpty else { return }
        racyLock {
            for key in actionReads {
                racyReadState.inFlightReads.removeValue(forKey: key)
                racyReadState.changed.removeValue(forKey: key)
            }
            for key in actionReadsAfterSettle { racyReadState.afterSettle.removeValue(forKey: key) }
        }
    }

    /// An assertion (`expect`, `require`, `settle`) starting or finishing, or the end of the
    /// test: report what changed under the test's reads since the last one, and the reads
    /// right after a settle. Reads still in flight stay watched until the model is quiet
    /// (`quiet`) or the test writes.
    func _racyCheckpoint(at fileAndLine: FileAndLine, quiet: Bool = false, endsSettle: Bool = true) {
        let (changed, afterSettle) = racyLock {
            defer {
                racyReadState.changed.removeAll()
                racyReadState.afterSettle.removeAll()
                if quiet { racyReadState.inFlightReads.removeAll() }
                if endsSettle { racyReadState.settleSite = nil }
            }
            return (Array(racyReadState.changed.values), Array(racyReadState.afterSettle.values))
        }
        for candidate in changed {
            let dedupe = "changed|\(fileAndLine)|\(candidate.model).\(candidate.property)"
            guard racyLock({ racyReadState.reported.insert(dedupe).inserted }) else { continue }
            let caller = _RacyStackClassifier.readerName(candidate.stack, modelType: candidate.modelType)
            _reportRacyRead(
                fails: true, rule: "changed_afterwards", model: candidate.model, property: candidate.property, caller: caller,
                message: """
                    \(candidate.model).\(candidate.property) was read outside expect (in \(caller)) \
                    while the model still had work running, and that work changed it before this point. \
                    The read raced the model: assert it with `await expect { … }`, or wait with \
                    `await settle { … }` before reading. If the test reads while the model works \
                    on purpose, turn the check off with \
                    `.modelTesting(diagnostics: .removing(.racyReads))`.
                    """,
                at: fileAndLine
            )
        }
        for (candidate, site) in afterSettle {
            let dedupe = "settle|\(site)|\(candidate.model).\(candidate.property)"
            guard racyLock({ racyReadState.reported.insert(dedupe).inserted }) else { continue }
            let caller = _RacyStackClassifier.readerName(candidate.stack, modelType: candidate.modelType)
            _reportRacyRead(
                fails: false, rule: "after_settle", model: candidate.model, property: candidate.property, caller: caller,
                message: """
                    \(candidate.model).\(candidate.property) was read outside expect right after this \
                    settle() (in \(caller)). settle() is not a flush for a following read: assert it \
                    with `await expect { … }`, which also counts the read for exhaustivity. For a \
                    check that something did not happen, use `await settle { … }` with the condition.
                    """,
                at: site
            )
        }
    }

    /// A `settle()` passed and reset: with `.readsAfterSettle`, reads until the next assertion
    /// or write are suspect, unless the settle is in a helper rather than the test itself.
    func _racyNoteSettled(at fileAndLine: FileAndLine) {
        _racyCheckpoint(at: fileAndLine, quiet: true)
        guard _readsAfterSettleEnabled, !_racySettleIsInHelper() else { return }
        racyLock { racyReadState.settleSite = fileAndLine }
    }

    private func _reportRacyRead(fails: Bool, rule: String, model: String, property: String, caller: String, message: String, at fileAndLine: FileAndLine) {
        if let path = _DiagnosticBits.logPath {
            ExhaustivityAudit.write([
                "kind": "racy_read",
                "rule": rule,
                "test": ExhaustivityAudit.currentTest?.id ?? "unknown",
                "model": model,
                "property": property,
                "caller": caller,
                "site": "\(fileAndLine.fileID):\(fileAndLine.line)",
            ], to: .init(logPath: path))
        }
        guard fails else { return _reportDiagnostic(message, at: fileAndLine) }
        if let observer = _RacyReads.failureObserver { return observer(message) }
        fail(message, at: fileAndLine)
    }

    /// The per-test executor's view of the caller: whether it is the test body's task, and
    /// whether the executor has no job outstanding. Nil without the executor.
    fileprivate func _racyExecutorState() -> (isTestBody: Bool, isIdle: () -> Bool)? {
        #if canImport(Dispatch)
        if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *),
           let exec = _TestExecutorBox.current as? _DrainTestExecutor {
            return (exec.isTestBodyTaskCurrent, { exec.isExecutorIdle })
        }
        #endif
        return nil
    }
}

/// The running test's module and function name (`lostSlipDrag()`), from Swift Testing.
private func _racyCurrentTest() -> (module: String, name: String)? {
    #if canImport(Testing) && compiler(>=6) && !os(Android)
    guard let test = Test.current, let name = test.id.nameComponents.last else { return nil }
    return (test.id.moduleName, name)
    #else
    return nil
    #endif
}

/// Whether the `settle()` that just passed was called from a function other than the
/// running test (a setup helper), judged by its `#function` against the test's name.
private func _racySettleIsInHelper() -> Bool {
    guard let function = _RacyReads.settleFunction, let test = _racyCurrentTest() else { return false }
    return function != test.name
}

/// The caller's raw call stack, outermost frame first. Empty when it can't be taken whole.
private func _racyCallStack() -> [UInt] {
    #if canImport(Darwin)
    let capacity = 256
    return withUnsafeTemporaryAllocation(of: UnsafeMutableRawPointer?.self, capacity: capacity) { buffer in
        let count = Int(backtrace(buffer.baseAddress, Int32(capacity)))
        // A full buffer may have lost its outermost frames: stacks wouldn't line up.
        guard count > 0, count < capacity else { return [] }
        var frames: [UInt] = []
        frames.reserveCapacity(count)
        for index in stride(from: count - 1, through: 0, by: -1) {
            frames.append(UInt(bitPattern: buffer[index]))
        }
        return frames
    }
    #else
    return []
    #endif
}

/// Tells, from call stacks, whether a read on the test's task is the test's own and whether
/// a read and a write belong to the same call from the test.
private enum _RacyStackClassifier {
    /// Modules whose frames are infrastructure, never the test or the model.
    static let runtimeModules: Set<String> = [
        "Swift", "_Concurrency", "SwiftModel", "Testing", "XCTest", "Foundation", "Dispatch",
        "_StringProcessing", "Observation", "Synchronization", "Dependencies", "IssueReporting",
        "ConcurrencyExtras",
    ]

    struct Key: Hashable {
        var stack: [UInt]
        var testModule: String?
    }
    /// Per stack: the read model's type when the read is the test's, nil when it is the model's.
    struct Verdict {
        /// Nil when the read is the model's.
        var modelType: String?
    }
    nonisolated(unsafe) private static var testReads: [Key: Verdict] = [:]
    private static let lock = NSLock()

    /// The read model's type (`""` when the stack doesn't show it) if a read with this stack
    /// is the test's own; nil when model code running on the test's task made it: a model
    /// method the test awaited (no test frame below it), one that returns nothing, or model
    /// code the framework called back (`withAnchor()` running `onActivate`). Cached per stack.
    static func testReadModelType(_ stack: [UInt], testModule: String?) -> String? {
        guard !stack.isEmpty else { return nil }
        let key = Key(stack: stack, testModule: testModule)
        if let cached = lock.withLock({ testReads[key] }) { return cached.modelType }
        let type = modelType(stack)
        let result: String? = isModelRead(stack, modelType: type, testModule: testModule) ? nil : (type ?? "")
        lock.withLock {
            if testReads.count > 20_000 { testReads.removeAll() }
            testReads[key] = Verdict(modelType: result)
        }
        return result
    }

    private static func isModelRead(_ stack: [UInt], modelType: String?, testModule: String?) -> Bool {
        guard let first = firstUserFrame(stack) else { return true }
        // No frame of the running test's module: model code the test awaited, running on
        // after a suspension (its caller is no longer on the stack).
        if let testModule {
            if !stack[first...].contains(where: { _RacyFrameCache.frame(at: $0)?.module == testModule }) { return true }
        } else if isModelCode(stack[first], modelTypes: [modelType]) {
            return true
        }
        // A user frame called from SwiftModel, above the outermost user frame: a callback.
        var sawFramework = false
        for address in stack[(first + 1)...] {
            guard let frame = _RacyFrameCache.frame(at: address) else { continue }
            if frame.module == "SwiftModel" {
                sawFramework = true
            } else if sawFramework, frame.isUser {
                return true
            }
        }
        return isInVoidModelMethod(stack, modelType: modelType, testModule: testModule)
    }

    /// Whether the call the test made into model code is a method that returns nothing: what it
    /// reads can't reach the test. An extension the test's module declares is the test's own
    /// code (`func check() { #expect(value == 1) }`), unless the model is declared there too.
    private static func isInVoidModelMethod(_ stack: [UInt], modelType: String?, testModule: String?) -> Bool {
        var call: _RacyFrameCache.Frame?
        for address in stack {
            guard let frame = _RacyFrameCache.frame(at: address), frame.isUser else { continue }
            if isModelCode(address, modelTypes: [modelType]) {
                if call == nil { call = frame }
            } else if testModule == nil || frame.module == testModule {
                // The test's code, further in: a closure of the test that the model called.
                call = nil
            }
        }
        guard let call, call.returnsNothing else { return false }
        return testModule.map { !call.function.contains("(extension in \($0))") } ?? true
    }

    /// The type of the model a read or write reached: the type whose property accessor is the
    /// innermost frame of user code (the `@Model`-generated accessor). Demangled.
    static func modelType(_ stack: [UInt]) -> String? {
        for address in stack.reversed() {
            guard let frame = _RacyFrameCache.frame(at: address), frame.isUser else { continue }
            if let type = frame.accessorType {
                lock.withLock { _ = seenModelTypes.insert(type) }
            }
            return frame.accessorType
        }
        return nil
    }

    /// The model types whose properties reads and writes have reached, demangled: what
    /// counts as model code, whatever module it is in.
    nonisolated(unsafe) private static var seenModelTypes: Set<String> = []

    /// Whether a read and a write belong to the same call from the test: their stacks split
    /// inside model code, above the test's own frame. Reads and writes the test makes
    /// directly split in the test's frame; ones in separate runs of the test body split below
    /// it.
    static func isSameCall(_ a: [UInt], _ b: [UInt], modelTypes: [String?], testModule: String?) -> Bool {
        guard !a.isEmpty, !b.isEmpty, let first = firstUserFrame(a) else { return false }
        var split = 0
        while split < a.count, split < b.count, a[split] == b[split] { split += 1 }
        guard split > first, split < a.count, split < b.count else { return false }
        return isModelCode(a[split], modelTypes: modelTypes)
    }

    /// A readable name for the code that made the read: the innermost user frame outside the
    /// read model's own members.
    static func readerName(_ stack: [UInt], modelType: String?) -> String {
        var fallback: String?
        for address in stack.reversed() {
            guard let frame = _RacyFrameCache.frame(at: address), frame.isUser else { continue }
            if fallback == nil { fallback = frame.function }
            if let modelType, !modelType.isEmpty, frame.isMember(of: modelType) { continue }
            return frame.function
        }
        return fallback ?? "?"
    }

    private static func firstUserFrame(_ stack: [UInt]) -> Int? {
        stack.indices.first { _RacyFrameCache.frame(at: stack[$0])?.isUser == true }
    }

    /// Model code: SwiftModel itself, or a member of a model type (a method, an accessor, a
    /// closure in one, an extension in any module): one of the given types or any whose
    /// properties a read or write has reached. Decided by type, not by module, so a model
    /// declared in a test module and a helper in a test-support module are both told right.
    private static func isModelCode(_ address: UInt, modelTypes: [String?]) -> Bool {
        guard let frame = _RacyFrameCache.frame(at: address), let module = frame.module else { return false }
        if module == "SwiftModel" { return true }
        if runtimeModules.contains(module) { return false }
        if modelTypes.contains(where: { type in type.map { !$0.isEmpty && frame.isMember(of: $0) } ?? false }) { return true }
        let seen = lock.withLock { seenModelTypes }
        return seen.contains { frame.isMember(of: $0) }
    }
}

/// Symbol lookups for return addresses, cached: a test reads from the same few call sites
/// over and over.
private enum _RacyFrameCache {
    struct Frame {
        var module: String?
        var symbol: String
        /// Swift code outside the runtime modules, other than a compiler thunk.
        var isUser: Bool
        /// The demangled function, without async partial-function wrapping.
        var function: String
        /// For a property accessor, its type (`Module.Type`), demangled.
        var accessorType: String?

        /// Whether this is a function, not a closure, that returns `Void`.
        var returnsNothing: Bool {
            function.hasSuffix(" -> ()") && !function.hasSuffix(" -> () -> ()") && !function.hasPrefix("closure #")
        }

        /// Whether this is a member of `type`, or a closure in one.
        func isMember(of type: String) -> Bool {
            function.hasPrefix(type + ".") || function.contains(" " + type + ".") || function.contains(":" + type + ".")
        }
    }
    nonisolated(unsafe) private static var frames: [UInt: Frame?] = [:]
    private static let lock = NSLock()

    static func frame(at address: UInt) -> Frame? {
        if let cached = lock.withLock({ frames[address] }) { return cached }
        var frame: Frame?
        #if canImport(Darwin)
        var info = Dl_info()
        if address != 0, dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let name = info.dli_sname {
            var symbol = String(cString: name)
            if symbol.hasPrefix("_$s") { symbol.removeFirst() }
            if symbol.hasPrefix("$s") {
                let module = _mangledModule(of: symbol)
                let isUser = module.map { !_RacyStackClassifier.runtimeModules.contains($0) } ?? false
                let function = _demangledFunction(symbol)
                frame = Frame(
                    module: module, symbol: symbol, isUser: isUser && !_isThunk(symbol),
                    function: function, accessorType: _accessorType(function)
                )
            }
        }
        #endif
        lock.withLock { frames[address] = .some(frame) }
        return frame
    }
}

/// The demangled function name, without the async partial-function wrapping
/// (`(1) suspend resume partial function for …`).
private func _demangledFunction(_ symbol: String) -> String {
    var name = _demangle(symbol)
    if name.hasPrefix("("), let range = name.range(of: " partial function for ") {
        name = String(name[range.upperBound...])
    }
    return name
}

/// The type of a property accessor (`Module.Type.value.getter : Swift.Int`), or nil.
private func _accessorType(_ function: String) -> String? {
    for marker in [".getter :", ".setter :", ".read :", ".modify :", "._read :", "._modify :", ".unsafeAddressor :", ".unsafeMutableAddressor :"] {
        guard let range = function.range(of: marker) else { continue }
        let head = function[..<range.lowerBound]
        guard let dot = head.lastIndex(of: ".") else { return nil }
        return String(head[..<dot])
    }
    return nil
}

/// Whether a mangled symbol is a compiler thunk (key path accessor, reabstraction, partial
/// apply forwarder, protocol witness, merged function), not code someone wrote.
private func _isThunk(_ symbol: String) -> Bool {
    for suffix in ["TK", "Tk", "TR", "Tr", "TA", "Tm", "TW", "Tq", "TO", "To"] where symbol.hasSuffix(suffix) {
        return true
    }
    return false
}

@_silgen_name("swift_demangle")
private func _swiftDemangle(
    _ mangledName: UnsafePointer<CChar>?, _ mangledNameLength: UInt,
    _ outputBuffer: UnsafeMutablePointer<CChar>?, _ outputBufferSize: UnsafeMutablePointer<UInt>?,
    _ flags: UInt32
) -> UnsafeMutablePointer<CChar>?

private func _demangle(_ symbol: String) -> String {
    symbol.withCString { cString in
        guard let result = _swiftDemangle(cString, UInt(strlen(cString)), nil, nil, 0) else { return symbol }
        defer { free(result) }
        return String(cString: result)
    }
}

/// The module of a mangled Swift symbol (`$s` + length-prefixed module).
private func _mangledModule(of symbol: String) -> String? {
    guard let range = symbol.range(of: "$s") else { return nil }
    var index = range.upperBound
    var digits = ""
    while index < symbol.endIndex, let d = symbol[index].wholeNumberValue {
        digits.append(Character(String(d)))
        index = symbol.index(after: index)
    }
    guard let count = Int(digits), count > 0,
          let end = symbol.index(index, offsetBy: count, limitedBy: symbol.endIndex) else { return nil }
    return String(symbol[index..<end])
}


