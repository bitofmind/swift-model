import Foundation
#if canImport(Dispatch)
import Dispatch
#endif

// MARK: - Memoize recompute counters (set SWIFT_MODEL_MEMOIZE_STATS to enable)
//
// A measurement for deciding whether memoize should stop re-evaluating values nobody reads.
// Today a dependency change schedules a background re-evaluation whether or not anything
// reads the memoize again. With `SWIFT_MODEL_MEMOIZE_STATS` set, every memoize counts:
//
// - first: first evaluations;
// - background: background re-evaluations, and their total `produce()` time;
// - unread: background re-evaluations whose result nothing read before the next dependency
//   change or the model's removal. This includes re-evaluations for live observers that
//   found the value unchanged and so notified nobody (nothing re-reads then);
// - unobserved: background re-evaluations run when nothing had read the memoize since its
//   observers were last notified. Observers stay subscribed only by reading again, so none
//   was live: these are what a lazy memoize (re-evaluate in the background only for a
//   possible live observer, otherwise wait for a read) would skip;
// - read recomputes: reads that found the value dirty and computed it inline. Usually the
//   queued background re-evaluation computes it again; for a memoize made dirty only by a
//   memoize it reads, none is queued and the read is the only computation.
//
// The report is a table, per memoize (model type and key) sorted by the time spent on
// unobserved, then unread, re-evaluations, then the totals. A value left unread at the end is not counted as
// unread: nothing changed after it.
//
// - `SWIFT_MODEL_MEMOIZE_STATS=1` writes it to standard error at process exit.
// - `SWIFT_MODEL_MEMOIZE_STATS=<path>` writes it to that file instead, rewritten once a
//   second while the counts change and again at exit, so a process that is killed (an app
//   ended by `simctl terminate` or `devicectl … terminate`) still leaves its counts, missing
//   at most its last second. A relative path is resolved against the process's temporary
//   directory (inside the app's container on iOS), and the full path is printed to standard
//   error when counting starts.
//
// Off by default (in tests, `.memoizeStats` turns it on per tree). Off, a memoize records
// nothing, and a read pays one check of a field of its cache entry.

enum MemoizeStats {
    static let isEnabled: Bool = {
        guard let value = ProcessInfo.processInfo.environment["SWIFT_MODEL_MEMOIZE_STATS"] else { return false }
        return !value.isEmpty && value != "0"
    }()

    /// The file the report goes to, or nil for standard error at exit.
    static let filePath: String? = {
        guard let value = ProcessInfo.processInfo.environment["SWIFT_MODEL_MEMOIZE_STATS"] else { return nil }
        return reportPath(for: value)
    }()

    /// The report file a value of `SWIFT_MODEL_MEMOIZE_STATS` names, or nil when it names none.
    static func reportPath(for value: String) -> String? {
        guard !value.isEmpty, !["0", "1", "true", "yes"].contains(value.lowercased()) else { return nil }
        if value.hasPrefix("/") { return value }
        return (NSTemporaryDirectory() as NSString).appendingPathComponent(value)
    }

    struct Counts: Equatable, Sendable {
        var first = 0
        var background = 0
        var backgroundNanos: UInt64 = 0
        var unread = 0
        var unreadNanos: UInt64 = 0
        var readRecomputes = 0
        var readRecomputeNanos: UInt64 = 0
        var unobserved = 0
        var unobservedNanos: UInt64 = 0

        mutating func add(_ other: Counts) {
            first += other.first
            background += other.background
            backgroundNanos += other.backgroundNanos
            unread += other.unread
            unreadNanos += other.unreadNanos
            readRecomputes += other.readRecomputes
            readRecomputeNanos += other.readRecomputeNanos
            unobserved += other.unobserved
            unobservedNanos += other.unobservedNanos
        }
    }

    enum Event {
        case first
        case background(nanos: UInt64)
        case unread(nanos: UInt64)
        case readRecompute(nanos: UInt64)
        case unobserved(nanos: UInt64)
    }

    private static let counts = LockedValue<[String: Counts]>([:])
    /// Bumped on every recorded event, so the file writer rewrites only after a change.
    private static let generation = LockedValue<UInt64>(0)

    private static let startReporting: Void = {
        atexit { MemoizeStats.writeReport() }
        if let filePath {
            FileHandle.standardError.write(Data("SwiftModel memoize stats: writing to \(filePath)\n".utf8))
            startFileWriter(path: filePath, intervalNanos: 1_000_000_000) { false }
        }
    }()

    static func record(_ event: Event, for label: String) {
        _ = startReporting
        generation.withValue { $0 &+= 1 }
        counts.withValue { counts in
            switch event {
            case .first:
                counts[label, default: Counts()].first += 1
            case .background(let nanos):
                counts[label, default: Counts()].background += 1
                counts[label, default: Counts()].backgroundNanos += nanos
            case .unread(let nanos):
                counts[label, default: Counts()].unread += 1
                counts[label, default: Counts()].unreadNanos += nanos
            case .readRecompute(let nanos):
                counts[label, default: Counts()].readRecomputes += 1
                counts[label, default: Counts()].readRecomputeNanos += nanos
            case .unobserved(let nanos):
                counts[label, default: Counts()].unobserved += 1
                counts[label, default: Counts()].unobservedNanos += nanos
            }
        }
    }

    static func snapshot() -> [String: Counts] {
        counts.value
    }

    static func reset() {
        counts.setValue([:])
    }

    static func now() -> UInt64 {
        #if canImport(Dispatch)
        return DispatchTime.now().uptimeNanoseconds
        #else
        return UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        #endif
    }

    static func report(_ counts: [String: Counts]) -> String {
        func ms(_ nanos: UInt64) -> String {
            String(format: "%.1f", Double(nanos) / 1_000_000)
        }
        func row(_ label: String, _ c: Counts) -> String {
            "\(label)\tfirst \(c.first)\tbackground \(c.background) (\(ms(c.backgroundNanos)) ms)"
                + "\tunread \(c.unread) (\(ms(c.unreadNanos)) ms)"
                + "\tread recomputes \(c.readRecomputes) (\(ms(c.readRecomputeNanos)) ms)"
                + "\tunobserved \(c.unobserved) (\(ms(c.unobservedNanos)) ms)"
        }

        var total = Counts()
        for c in counts.values { total.add(c) }
        let rows = counts.sorted {
            ($0.value.unobservedNanos, $0.value.unreadNanos, $0.key) > ($1.value.unobservedNanos, $1.value.unreadNanos, $1.key)
        }

        var lines = ["SwiftModel memoize stats (SWIFT_MODEL_MEMOIZE_STATS)"]
        lines += rows.map { row($0.key, $0.value) }
        lines.append(row("TOTAL", total))
        return lines.joined(separator: "\n") + "\n"
    }

    private static func writeReport() {
        if let filePath {
            writeReport(toFile: filePath)
            return
        }
        let counts = snapshot()
        guard !counts.isEmpty else { return }
        FileHandle.standardError.write(Data(report(counts).utf8))
    }

    /// Replaces the file with the current report, atomically, so a reader (or a kill
    /// mid-write) never sees half a table.
    static func writeReport(toFile path: String) {
        let counts = snapshot()
        guard !counts.isEmpty else { return }
#if os(WASI)
        // No atomic writes on WASI (no temporary files). Nor threads: only the exit report
        // writes, so no reader sees a half-written file.
        try? Data(report(counts).utf8).write(to: URL(fileURLWithPath: path))
#else
        try? Data(report(counts).utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
#endif
    }

    /// Rewrites the report file every `intervalNanos` while the counts change, on a plain
    /// thread (not the cooperative pool or a dispatch queue, which a busy app can starve),
    /// until `shouldStop` returns true. Without threads (WASM) only the exit report is written.
    static func startFileWriter(path: String, intervalNanos: UInt64, shouldStop: @escaping @Sendable () -> Bool) {
#if canImport(Dispatch)
        let thread = Thread {
            var written: UInt64 = 0
            while !shouldStop() {
                Thread.sleep(forTimeInterval: Double(intervalNanos) / 1_000_000_000)
                let current = generation.value
                if current != written {
                    written = current
                    writeReport(toFile: path)
                }
            }
        }
        thread.name = "SwiftModel memoize stats"
        thread.start()
#endif
    }
}
