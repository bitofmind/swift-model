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
//   change or the model's removal. A lazy memoize would have skipped these;
// - read recomputes: reads that found the value dirty and computed it inline, before the
//   queued background re-evaluation, which then computes it again.
//
// At process exit it writes a table to standard error, per memoize (model type and key)
// sorted by the time spent on unread re-evaluations, then the totals. A value left
// unread at exit is not counted as unread: nothing changed after it.
//
// Off by default (in tests, `.memoizeStats` turns it on per tree). Off, a memoize records
// nothing, and a read pays one check of a field of its cache entry.

enum MemoizeStats {
    static let isEnabled: Bool = {
        guard let value = ProcessInfo.processInfo.environment["SWIFT_MODEL_MEMOIZE_STATS"] else { return false }
        return !value.isEmpty && value != "0"
    }()

    struct Counts: Equatable, Sendable {
        var first = 0
        var background = 0
        var backgroundNanos: UInt64 = 0
        var unread = 0
        var unreadNanos: UInt64 = 0
        var readRecomputes = 0
        var readRecomputeNanos: UInt64 = 0

        mutating func add(_ other: Counts) {
            first += other.first
            background += other.background
            backgroundNanos += other.backgroundNanos
            unread += other.unread
            unreadNanos += other.unreadNanos
            readRecomputes += other.readRecomputes
            readRecomputeNanos += other.readRecomputeNanos
        }
    }

    enum Event {
        case first
        case background(nanos: UInt64)
        case unread(nanos: UInt64)
        case readRecompute(nanos: UInt64)
    }

    private static let counts = LockedValue<[String: Counts]>([:])
    private static let registerExitReport: Void = {
        atexit { MemoizeStats.writeReport() }
    }()

    static func record(_ event: Event, for label: String) {
        _ = registerExitReport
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
        }

        var total = Counts()
        for c in counts.values { total.add(c) }
        let rows = counts.sorted {
            ($0.value.unreadNanos, $0.value.unread, $0.key) > ($1.value.unreadNanos, $1.value.unread, $1.key)
        }

        var lines = ["SwiftModel memoize stats (SWIFT_MODEL_MEMOIZE_STATS)"]
        lines += rows.map { row($0.key, $0.value) }
        lines.append(row("TOTAL", total))
        return lines.joined(separator: "\n") + "\n"
    }

    private static func writeReport() {
        let counts = snapshot()
        guard !counts.isEmpty else { return }
        FileHandle.standardError.write(Data(report(counts).utf8))
    }
}
