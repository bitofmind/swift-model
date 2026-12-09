import Foundation

/// `.racyReads` diagnostics: a read of tracked model state, made by the test's own code
/// outside an `expect` / `require` / `settle` predicate, whose value the test can't rely on.
///
/// Two rules:
/// - **After settle**: a read right after a `settle()`, before anything else happened to
///   the model. `settle()` is not a flush for a following `#expect`; the check belongs in
///   an `expect` predicate.
/// - **Changed afterwards**: a read made while the model still had work in flight (a job on
///   the test executor, a pending background or main-queue update), whose property that
///   work then wrote before the test's next assertion. The test read a value that was
///   about to change.
///
/// Only reads on the test body's own task count, and of those only reads whose calling
/// frame is outside the model's own module, so a model method the test calls
/// synchronously (which reads its own state on the test's task) is not mistaken for the
/// test reading. Needs the per-test executor (macOS 15+) and symbol lookup (Darwin);
/// elsewhere nothing is reported.
/// Reads that are part of an assertion but run outside a predicate context (`require`
/// re-evaluating its expression to return the value) are not the test's own reads.
enum _RacyReads {
    @TaskLocal static var inAssertion = false
}

struct RacyReadKey: Hashable {
    let context: ObjectIdentifier
    let path: AnyKeyPath
}

struct RacyReadState {
    struct Candidate {
        var model: String
        var property: String
        /// Nil while the reading frame is being resolved.
        var caller: String?
    }
    /// The last `settle()` that passed, until the next assertion or model write.
    var settleSite: FileAndLine?
    /// Reads made while work was in flight, since the last checkpoint.
    var inFlightReads: [RacyReadKey: Candidate] = [:]
    /// In-flight reads whose property was written afterwards by the model's own work.
    var changed: [RacyReadKey: Candidate] = [:]
    /// Dedupe keys of findings already reported in this test.
    var reported: Set<String> = []
}

extension TestAccess {
    /// Called from `willAccess` for a read outside any predicate, when `.racyReads` is on.
    func _noteRacyCandidateRead<M: Model, Value>(context: Context<M>, path: WritableKeyPath<M._ModelState, Value>) {
        guard !_RacyReads.inAssertion, let exec = _racyExecutorState(), exec.isTestBody else { return }
        let settleSite = lock { racyReadState.settleSite }
        let inFlight = settleSite == nil && !(exec.isIdle() && backgroundCall.isIdle && self.context.mainCallQueue.isIdle)
        guard settleSite != nil || inFlight else { return }

        // Note an in-flight read first, before naming it and resolving who made it, so a
        // write by the model's work in the meantime is still seen as coming after.
        let key = RacyReadKey(context: ObjectIdentifier(context), path: path)
        if inFlight {
            let isNew: Bool = lock {
                guard racyReadState.inFlightReads[key] == nil, racyReadState.changed[key] == nil else { return false }
                racyReadState.inFlightReads[key] = .init(model: "", property: "", caller: nil)
                return true
            }
            guard isNew else { return }
        }

        let model = context.typeDescription
        let property: String = {
            if M._ModelState.self == _EmptyModelState.self { return "?" }
            return propertyName(from: context._modelSeed, path: M._modelStateKeyPath.appending(path: path)) ?? "?"
        }()
        let dedupe = settleSite.map { "settle|\($0)|\(model).\(property)" }
        if let dedupe, lock({ racyReadState.reported.contains(dedupe) }) { return }

        // Who is reading: the test, or model code the test called?
        let modelModule = String(reflecting: M.self).split(separator: ".").first.map(String.init) ?? ""
        let testModule = ExhaustivityAudit.currentTest.flatMap { $0.id.split(separator: "/").first.map(String.init) }
        let caller = _racyReadCaller(modelModule: modelModule, property: property, testModule: testModule)

        if inFlight {
            lock {
                if let caller {
                    let resolved = RacyReadState.Candidate(model: model, property: property, caller: caller)
                    if racyReadState.inFlightReads[key] != nil { racyReadState.inFlightReads[key] = resolved }
                    if racyReadState.changed[key] != nil { racyReadState.changed[key] = resolved }
                } else {
                    racyReadState.inFlightReads.removeValue(forKey: key)
                    racyReadState.changed.removeValue(forKey: key)
                }
            }
            return
        }

        guard let settleSite, let dedupe, let caller else { return }
        let isNew = lock { racyReadState.reported.insert(dedupe).inserted }
        guard isNew else { return }
        _reportRacyRead(
            rule: "after_settle", model: model, property: property, caller: caller,
            message: """
                \(model).\(property) was read outside expect right after this settle() (in \(caller)). \
                settle() is not a flush for a following read: assert it with `await expect { … }`, \
                which waits for the value and counts the read for exhaustivity. For a check that \
                something did not happen, use `await settle { … }` with the condition.
                """,
            at: settleSite
        )
    }

    /// Called from `didModify` when `.racyReads` is on.
    func _noteRacyWrite<M: Model, Value>(context: Context<M>, path: WritableKeyPath<M._ModelState, Value>) {
        let byTestBody = _racyExecutorState()?.isTestBody ?? false
        let key = RacyReadKey(context: ObjectIdentifier(context), path: path)
        lock {
            // After a settle the model is quiet, so any write is the test acting again.
            racyReadState.settleSite = nil
            if byTestBody {
                // The test acted after its reads: later changes may be its own doing.
                racyReadState.inFlightReads.removeAll()
            } else if let candidate = racyReadState.inFlightReads.removeValue(forKey: key) {
                racyReadState.changed[key] = candidate
            }
        }
    }

    /// An assertion (`expect`, `require`, `settle`) starting or finishing, or the end of the
    /// test: report what changed under the test's reads since the last one. Reads still in
    /// flight stay watched until the model is quiet (`quiet`) or the test writes.
    func _racyCheckpoint(at fileAndLine: FileAndLine, quiet: Bool = false, endsSettle: Bool = true) {
        let changed: [RacyReadState.Candidate] = lock {
            defer {
                // A read whose caller is still being resolved stays until it is.
                racyReadState.changed = racyReadState.changed.filter { $0.value.caller == nil }
                if quiet { racyReadState.inFlightReads.removeAll() }
                if endsSettle { racyReadState.settleSite = nil }
            }
            return racyReadState.changed.values.filter { $0.caller != nil }
        }
        for candidate in changed {
            let caller = candidate.caller ?? "?"
            let dedupe = "changed|\(fileAndLine)|\(candidate.model).\(candidate.property)"
            let isNew = lock { racyReadState.reported.insert(dedupe).inserted }
            guard isNew else { continue }
            _reportRacyRead(
                rule: "changed_afterwards", model: candidate.model, property: candidate.property, caller: caller,
                message: """
                    \(candidate.model).\(candidate.property) was read outside expect (in \(caller)) \
                    while the model still had work running, and that work changed it before this point. \
                    The read raced the model: assert it with `await expect { … }`.
                    """,
                at: fileAndLine
            )
        }
    }

    /// A `settle()` passed and reset: reads until the next assertion or write are suspect.
    func _racyNoteSettled(at fileAndLine: FileAndLine) {
        _racyCheckpoint(at: fileAndLine, quiet: true)
        lock { racyReadState.settleSite = fileAndLine }
    }

    private func _reportRacyRead(rule: String, model: String, property: String, caller: String, message: String, at fileAndLine: FileAndLine) {
        if let path = ModelTestingDiagnostics.logPath {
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
        _reportKnownIssue(message, at: fileAndLine)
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

/// The function that read the property: the first frame above the read that is outside
/// SwiftModel, skipping property accessors of the model's module (the property's own getter,
/// and computed properties built on it). Nil when that frame is model code: a method of the
/// model's type, or any non-accessor in the model's module when tests live elsewhere. Returns
/// the reading function's mangled symbol.
private func _racyReadCaller(modelModule: String, property: String, testModule: String?) -> String? {
    let propertyMangling = "\(property.utf8.count)\(property)"
    var modelTypePrefix: Substring?
    for address in Thread.callStackReturnAddresses.dropFirst(2) {
        guard let frame = _RacyFrameCache.frame(at: address.uintValue), let module = frame.module else { continue }
        if module == "SwiftModel" || module == "Swift" || module == "Foundation" { continue }
        let symbol = frame.symbol
        if module == modelModule && frame.isAccessor {
            // The first one is the property's own accessor: `$s<model type><property>…`.
            // Its prefix is the model type as it mangles at the start of a symbol.
            if modelTypePrefix == nil, let range = symbol.range(of: propertyMangling) {
                modelTypePrefix = symbol[..<range.lowerBound]
            }
            continue
        }
        // A method of the model (or a closure in one).
        if let modelTypePrefix, symbol.hasPrefix(modelTypePrefix) { return nil }
        if let testModule, module == modelModule && module != testModule { return nil }
        return _demangle(symbol)
    }
    return nil
}

/// Symbol lookups for return addresses, cached: `dladdr` per frame is cheap next to
/// `Thread.callStackSymbols`, and a test reads from the same few call sites over and over.
private enum _RacyFrameCache {
    struct Frame {
        var module: String?
        var symbol: String
        var isAccessor: Bool
    }
    nonisolated(unsafe) private static var frames: [UInt: Frame?] = [:]
    private static let lock = NSLock()

    static func frame(at address: UInt) -> Frame? {
        if let cached = lock.withLock({ frames[address] }) { return cached }
        var frame: Frame?
        #if canImport(Darwin)
        // Darwin only for now: elsewhere frames don't resolve, so nothing is reported.
        var info = Dl_info()
        if address != 0, dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let name = info.dli_sname {
            var symbol = String(cString: name)
            if symbol.hasPrefix("_$s") { symbol.removeFirst() }
            if symbol.hasPrefix("$s") {
                frame = Frame(module: _mangledModule(of: symbol), symbol: symbol, isAccessor: _isAccessor(symbol))
            }
        }
        #endif
        lock.withLock { frames[address] = .some(frame) }
        return frame
    }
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

/// Whether a mangled symbol is a property or subscript accessor (getter, read/modify
/// coroutine), possibly specialised or a closure inside one.
private func _isAccessor(_ symbol: String) -> Bool {
    for marker in ["vg", "vr", "vM", "ig", "ir", "iM"] {
        if symbol.hasSuffix(marker) || symbol.contains(marker + "T") || symbol.contains(marker + "S") && symbol.hasSuffix("_") {
            return true
        }
    }
    return false
}

/// The module of a Swift symbol in a `callStackSymbols` line (`$s` + length-prefixed module).
private func _mangledModule(of line: String) -> String? {
    guard let range = line.range(of: "$s") else { return nil }
    var index = range.upperBound
    var digits = ""
    while index < line.endIndex, let d = line[index].wholeNumberValue {
        digits.append(Character(String(d)))
        index = line.index(after: index)
    }
    guard let count = Int(digits), count > 0,
          let end = line.index(index, offsetBy: count, limitedBy: line.endIndex) else { return nil }
    return String(line[index..<end])
}
