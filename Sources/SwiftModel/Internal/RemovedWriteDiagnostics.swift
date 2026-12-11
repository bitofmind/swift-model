import Foundation

// Helpers for naming the writer in a "Modifying a removed model" report (see
// `_ModelSourceBox._reportRemovedWrite`). They run only when that issue is reported.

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
func removedWriteCallStack(maxFrames: Int = 6) -> [String] {
#if canImport(Darwin)
    var frames = Thread.callStackSymbols.dropFirst().compactMap(parseFrame)
    // SwiftModel's own frames sit on top: the accessor, the write subscript, this report.
    while let first = frames.first, first.isSwiftModel { frames.removeFirst() }
    // Compiler glue repeats the frame next to it.
    frames.removeAll { $0.symbol.contains("partial apply forwarder") || $0.symbol.contains("thunk") }
    return frames.prefix(maxFrames).map { "  \($0.image)  \($0.symbol)" }
#else
    return []
#endif
}

#if canImport(Darwin)
private struct Frame {
    var image: String
    var symbol: String
    var mangled: String

    /// SwiftModel's frames, both when it is linked as a framework (the image is named
    /// `SwiftModel`) and statically (its symbols are mangled with the length-prefixed
    /// module name `10SwiftModel`). A module whose name merely starts with SwiftModel, such
    /// as `SwiftModelTests`, is not SwiftModel.
    var isSwiftModel: Bool {
        image == "SwiftModel" || mangled.hasPrefix("$s10SwiftModel") || mangled.hasPrefix("_$s10SwiftModel")
    }
}

/// A `backtrace_symbols` line, `"3  App  0x0000000100003f2c $s3App5ModelV3runyyF + 44"`,
/// as its image and its demangled symbol (without the offset).
private func parseFrame(_ line: String) -> Frame? {
    let parts = line.split(separator: " ", omittingEmptySubsequences: true)
    guard parts.count >= 4 else { return nil }
    var symbolParts = parts[3...]
    if symbolParts.count >= 3, symbolParts[symbolParts.endIndex - 2] == "+" {
        symbolParts = symbolParts.dropLast(2)
    }
    let mangled = symbolParts.joined(separator: " ")
    return Frame(image: String(parts[1]), symbol: swiftDemangle(mangled) ?? mangled, mangled: mangled)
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
