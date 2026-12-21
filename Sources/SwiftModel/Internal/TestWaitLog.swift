import Foundation

/// What a `.modelTesting` test is waiting in right now, so that a timeout can say where the
/// test was stuck instead of only that it was. Installed per test by the trait; elsewhere
/// `current` is nil and noting a wait does nothing.
package final class _TestWaitLog: @unchecked Sendable {
    // @unchecked: `waits` is guarded by `lock`.
    @TaskLocal package static var current: _TestWaitLog?

    private struct Wait {
        var id: Int
        var name: String
        var site: String?
        var startNs: UInt64
    }

    private let lock = NSLock()
    private var waits: [Wait] = []
    private var lastID = 0

    package init() {}

    /// Notes that the test waits in `name` (such as "expect") until the returned closure is
    /// called.
    static func begin(_ name: String, at site: @autoclosure () -> String? = nil) -> @Sendable () -> Void {
        guard let log = current else { return {} }
        let site = site()
        let id = log.lock.withLock {
            log.lastID += 1
            log.waits.append(Wait(id: log.lastID, name: name, site: site, startNs: _drainMonotonicNs()))
            return log.lastID
        }
        return { log.lock.withLock { log.waits.removeAll { $0.id == id } } }
    }

    /// Where the test is waiting, longest wait first: "expect at Module/File.swift:42 (12 s)".
    package var description: String {
        let now = _drainMonotonicNs()
        let waits = lock.withLock { self.waits }
        guard !waits.isEmpty else {
            return "The test was not in expect, require, settle, waitUntil or a clock's advance: its own code was running or waiting for something else."
        }
        return "The test was waiting in " + waits.map { wait in
            let seconds = now > wait.startNs ? Double(now - wait.startNs) / 1_000_000_000 : 0
            return wait.name + (wait.site.map { " at \($0)" } ?? "") + " (\(_wholeSeconds(seconds)))"
        }.joined(separator: ", in ") + "."
    }
}

extension FileAndLine {
    /// "Module/File.swift:42".
    var _shortDescription: String { "\(fileID):\(line)" }
}

func _wholeSeconds(_ seconds: Double) -> String {
    seconds < 10 ? "\((seconds * 10).rounded() / 10) s" : "\(Int(seconds.rounded())) s"
}
