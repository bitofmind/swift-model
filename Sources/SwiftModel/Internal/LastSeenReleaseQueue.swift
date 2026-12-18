import Foundation

/// Releases removed models' last-seen state a fixed time after their removal, outside tests.
///
/// A removed model keeps reading its last state for `lastSeenTimeToLive`; then its state is
/// reset to the initial one, which breaks any retain cycle through closures it stored (see
/// `Context.onRemoval`). This used to be one `Task` per removed model, sleeping the time to
/// live and holding the model's context strongly meanwhile: removing 10,000 rows started
/// 10,000 tasks and kept 10,000 contexts alive. Now every removal appends its release here
/// and one task drains the queue. A release holds no context, only what it needs to swap
/// the state: the `Reference` weakly and the hierarchy lock, a leaf object.
///
/// Every entry waits the same time, so deadlines are in insertion order and the queue is a
/// FIFO: draining stops at the first entry that isn't due.
final class LastSeenReleaseQueue: @unchecked Sendable {
    static let shared = LastSeenReleaseQueue(timeToLive: lastSeenTimeToLive)

    typealias Release = @Sendable () -> Void

    private let timeToLive: UInt64
    private let now: @Sendable () -> UInt64
    private let drainsOnItsOwn: Bool
    private let lock = NSLock()
    // Guarded by `lock`.
    private var deadlines: [UInt64] = []
    private var releases: [Release] = []
    private var head = 0
    private var isDraining = false

    /// - Parameters:
    ///   - timeToLive: Seconds from a removal to its release.
    ///   - now: Monotonic time in nanoseconds; tests pass their own.
    ///   - drainsOnItsOwn: Whether a task drains the queue. Tests that pass their own `now`
    ///     turn it off and call `drainDue()` themselves.
    init(timeToLive: TimeInterval, now: @escaping @Sendable () -> UInt64 = LastSeenReleaseQueue.monotonicNanoseconds, drainsOnItsOwn: Bool = true) {
        self.timeToLive = UInt64(timeToLive * 1_000_000_000)
        self.now = now
        self.drainsOnItsOwn = drainsOnItsOwn
    }

    /// Runs `release` once the time to live has passed.
    func schedule(_ release: @escaping Release) {
        let deadline = now() &+ timeToLive
        let startsDrain: Bool = lock {
            deadlines.append(deadline)
            releases.append(release)
            guard drainsOnItsOwn, !isDraining else { return false }
            isDraining = true
            return true
        }
        if startsDrain {
            Task.detached { [self] in await drainLoop() }
        }
    }

    /// The number of releases not yet run.
    var pendingCount: Int {
        lock { deadlines.count - head }
    }

    private func drainLoop() async {
        while let wait = drainDue() {
            try? await Task.sleep(nanoseconds: wait)
        }
    }

    /// Runs the releases that are due, outside the lock. Returns how long to wait for the
    /// next one, or nil when the queue is empty, which ends this drain (the next `schedule`
    /// starts another).
    func drainDue() -> UInt64? {
        let (due, wait): ([Release], UInt64?) = lock {
            let now = now()
            let start = head
            while head < deadlines.count, deadlines[head] <= now {
                head += 1
            }
            let due = Array(releases[start..<head])
            if head == deadlines.count {
                deadlines.removeAll()
                releases.removeAll()
                head = 0
                isDraining = false
                return (due, nil)
            }
            // Drop the consumed prefix once it is most of the storage.
            if head > 1024, head * 2 > deadlines.count {
                deadlines.removeFirst(head)
                releases.removeFirst(head)
                head = 0
            }
            return (due, deadlines[head] - now)
        }
        for release in due {
            release()
        }
        return wait
    }

    static func monotonicNanoseconds() -> UInt64 {
        #if canImport(Dispatch)
        return DispatchTime.now().uptimeNanoseconds
        #else
        return UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        #endif
    }
}
