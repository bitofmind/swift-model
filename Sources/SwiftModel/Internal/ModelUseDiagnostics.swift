import Foundation
import IssueReporting

// Reports about how code used a model ("Modifying a removed model", "Calling task() on an
// unanchored node", …) are raised inside SwiftModel, so the issue's own location says
// nothing about who did it. These helpers name the caller. They run only when such an
// issue is reported.

/// What the caller did, for the line that names where it ran.
enum ModelUse {
    case read, write, call

    var verb: String {
        switch self {
        case .read: return "Read from"
        case .write: return "Written from"
        case .call: return "Called from"
        }
    }
}

/// Reports `message` with what is known about the code that caused it: the model work
/// (`node.task`, `forEach`, …) it ran in, and on Apple platforms the calling stack with
/// SwiftModel's own frames dropped. Inside model work that has a call site, the issue is
/// recorded there, so Xcode and the test log point at user code instead of SwiftModel.
func reportModelUseIssue(_ message: String, _ use: ModelUse, fileID: StaticString = #fileID, filePath: StaticString = #filePath, line: UInt = #line, column: UInt = #column) {
    var text = message
    let owner = ModelAccess.taskOwner
    if let site = owner?.siteDescription {
        text += "\n\n\(use.verb) \(site)."
    }
    let stack = callerStack()
    if !stack.isEmpty {
        text += "\n\nCall stack:\n" + stack.joined(separator: "\n")
    }
    if let site = owner?.fileAndLine {
        reportIssue(text, fileID: site.fileID, filePath: site.filePath, line: site.line, column: site.column)
    } else {
        reportIssue(text, fileID: fileID, filePath: filePath, line: line, column: column)
    }
}

/// " (`count`)" for a tracked key path such as `\_State.count`, or "" when there is no
/// path or its description carries no name (no key-path reflection metadata).
func propertyLabel(_ path: AnyKeyPath?) -> String {
    guard let path, let name = propertyName(of: path) else { return "" }
    return " (`\(name)`)"
}

/// The property a tracked key path such as `\_State.count` names (`count`), or nil when
/// the key path's description carries no name (no key-path reflection metadata).
func propertyName(of path: AnyKeyPath) -> String? {
    let description = String(describing: path)
    guard let last = description.split(separator: ".").last, !last.hasPrefix("<"), !last.hasPrefix("\\") else { return nil }
    return String(last)
}

/// The calling stack, demangled, with SwiftModel's own frames on top and compiler glue
/// dropped, capped at `maxFrames`. Empty where frames can't be symbolicated (only Apple platforms
/// can, see `symbolicateAccessStack`).
///
/// An app pays for this on every report, so it stays cheap: it captures raw return addresses
/// and resolves frames one at a time, stopping once it has `maxFrames`. Symbolicating and
/// demangling the whole stack (a SwiftUI gesture runs 100+ frames deep) cost about 100 ms in
/// a Debug build, which made an app that reports on every touch feel slow. Resolving one frame
/// still costs about half a millisecond there, so a stack seen before (the same report from
/// the same call site) is answered from a cache keyed by its return addresses.
func callerStack(maxFrames: Int = 6) -> [String] {
#if canImport(Darwin)
    let addresses = Thread.callStackReturnAddresses.dropFirst().map(\.uintValue)
    let key = CallerStackKey(addresses: Array(addresses.prefix(callerStackKeyDepth)), maxFrames: maxFrames)
    if let cached = callerStackCache.withValue({ $0[key] }) { return cached }
    let frames = resolveCallerStack(addresses, maxFrames: maxFrames)
    callerStackCache.withValue { cache in
        if cache.count >= callerStackCacheLimit { cache.removeAll() }
        cache[key] = frames
    }
    return frames
#else
    return []
#endif
}

#if canImport(Darwin)
/// How many return addresses identify a call site. Deep enough to tell two callers of the
/// same helper apart, well past SwiftModel's own frames on top.
private let callerStackKeyDepth = 32
private let callerStackCacheLimit = 256

private struct CallerStackKey: Hashable {
    var addresses: [UInt]
    var maxFrames: Int
}

private let callerStackCache = LockedValue<[CallerStackKey: [String]]>([:])

private func resolveCallerStack(_ addresses: [UInt], maxFrames: Int) -> [String] {
    var frames: [String] = []
    // SwiftModel's own frames sit on top: the accessor, the write subscript, this report.
    var pastSwiftModel = false
    for address in addresses {
        guard frames.count < maxFrames else { break }
        guard let frame = resolveFrame(address) else { continue }
        if !pastSwiftModel {
            if frame.isSwiftModel { continue }
            pastSwiftModel = true
        }
        // Compiler glue repeats the frame next to it.
        let symbol = frame.symbol
        if symbol.contains("partial apply forwarder") || symbol.contains("thunk") { continue }
        frames.append("  \(frame.image)  \(symbol)")
    }
    return frames
}

private struct Frame {
    var image: String
    var mangled: String

    /// The demangled symbol. Computed only for frames that are kept or checked for glue.
    var symbol: String { swiftDemangle(mangled) ?? mangled }

    /// SwiftModel's frames, both when it is linked as a framework (the image is named
    /// `SwiftModel`) and statically (its symbols are mangled with the length-prefixed
    /// module name `10SwiftModel`). A module whose name merely starts with SwiftModel, such
    /// as `SwiftModelTests`, is not SwiftModel.
    var isSwiftModel: Bool {
        image == "SwiftModel" || mangled.hasPrefix("$s10SwiftModel") || mangled.hasPrefix("_$s10SwiftModel")
    }
}

/// A return address as its image's file name and its (mangled) symbol, the same lookup
/// `backtrace_symbols` makes. Nil when the address has no symbol.
private func resolveFrame(_ address: UInt) -> Frame? {
    var info = Dl_info()
    guard address != 0, dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let name = info.dli_sname else { return nil }
    let image = info.dli_fname.map { String(cString: $0) }.map { path in
        path.split(separator: "/").last.map(String.init) ?? path
    } ?? "???"
    return Frame(image: image, mangled: String(cString: name))
}

@_silgen_name("swift_demangle")
private func _swift_demangle(
    _ mangledName: UnsafePointer<CChar>?,
    _ mangledNameLength: UInt,
    _ outputBuffer: UnsafeMutablePointer<CChar>?,
    _ outputBufferSize: UnsafeMutablePointer<UInt>?,
    _ flags: UInt32
) -> UnsafeMutablePointer<CChar>?

private func swiftDemangle(_ symbol: String) -> String? {
    guard symbol.hasPrefix("$s") || symbol.hasPrefix("_$s") else { return nil }
    return symbol.withCString { cString in
        guard let result = _swift_demangle(cString, UInt(strlen(cString)), nil, nil, 0) else { return nil }
        defer { free(result) }
        return String(cString: result)
    }
}
#endif

/// The (model type, property) pairs already reported by `reportReadAfterReset`.
private let readAfterResetReported = LockedValue(Set<String>())

/// Reports a read of a removed model after `lastSeenTimeToLive` reset its state: the read
/// gets the state the model was anchored with, not its last one. Only an app's release
/// reports (a test scope resets at its end, and is never reported). Each model type and
/// property reports once per process, so a view that keeps rendering removed rows can't
/// flood the console, and the time since removal tells whether the window was too short.
func reportReadAfterReset<M: Model>(_ type: M.Type, _ path: AnyKeyPath?, removedAt: UInt64) {
    let property = propertyLabel(path)
    let key = "\(modelTypeName(M.self))\(property)"
    let isNew = readAfterResetReported.withValueInPlace { $0.insert(key).inserted }
    guard isNew else { return }
    let elapsed = Double(LastSeenReleaseQueue.monotonicNanoseconds() &- removedAt) / 1_000_000_000
    let seconds = (elapsed * 10).rounded() / 10
    reportModelUseIssue("Reading a removed \(modelTypeName(M.self)) model\(property) \(seconds) s after its removal. A removed model reads its last state for \(Int(lastSeenTimeToLive)) s, then its state is reset to the one it was anchored with, so this read gets that, not its last value. Code that outlives a model should stop reading it once it is removed: hold it with @ModelRef and check `isAlive`, or read the model that replaced it.", .read)
}
