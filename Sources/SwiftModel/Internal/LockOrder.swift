import Foundation

/// The order SwiftModel's locks are taken in, outermost first. A thread that holds a lock may
/// only take locks further down this list (or re-enter one it already holds). Two threads
/// that follow the same order can't deadlock on these locks.
///
/// Only the locks that can be held while other SwiftModel code runs are ranked. The other
/// locks guard a few lines each and take nothing while held.
enum LockRank: Int, Sendable {
    /// Outside the tree lock. Nothing uses this rank since `TestAccess` shares the tree's
    /// lock; it stays while the writers still call `acquireWriteLock()` first.
    case testAccess = 1
    /// `AnyContext.lock`: one per model tree, shared by every context in it.
    case tree = 2
    /// `Context.Reference.lock`: one per model.
    case reference = 3
}

/// Checks `LockRank` on every acquisition, on one thread, whether or not another thread is
/// competing for the locks at that moment. A lock-order deadlock needs two threads to meet in
/// a window of a few instructions; the wrong order that makes it possible is there every run.
///
/// Turned on with `SWIFT_MODEL_LOCK_ORDER`: `trap` stops the process at the first
/// acquisition out of order, `log` prints each distinct one and carries on. When it's off
/// (the default) the locks are plain `NSRecursiveLock`s, so it costs nothing.
///
/// Apple platforms only: elsewhere `NSRecursiveLock` can't be subclassed. The order is the
/// same code everywhere, so the macOS runs cover it.
enum LockOrder {
    enum Mode: Sendable { case off, log, trap }

    static let mode: Mode = {
        switch ProcessInfo.processInfo.environment["SWIFT_MODEL_LOCK_ORDER"] {
        case "trap"?: .trap
        case "log"?: .log
        default: .off
        }
    }()

    static func makeLock(_ rank: LockRank) -> NSRecursiveLock {
        #if canImport(ObjectiveC)
        mode == .off ? NSRecursiveLock() : OrderedRecursiveLock(rank: rank)
        #else
        NSRecursiveLock()  // swift-corelibs-foundation's can't be subclassed
        #endif
    }

    /// A lock this thread holds.
    struct Held {
        let id: ObjectIdentifier
        let rank: LockRank
        var depth: Int
    }

    /// Whether taking `rank` while holding `held` goes against the order. Two tree locks at
    /// once are allowed: a model grafted into another tree keeps its own lock, so walking
    /// between the two holds both. That order isn't checked.
    static func isOutOfOrder(acquiring rank: LockRank, id: ObjectIdentifier, holding held: [Held]) -> Bool {
        !held.contains { $0.id == id } && held.contains { $0.rank.rawValue > rank.rawValue || ($0.rank == rank && rank != .tree) }
    }

    #if canImport(ObjectiveC)
    private static let reported = LockedValue<Set<[UInt]>>([])

    static func violation(acquiring rank: LockRank, holding held: [Held]) {
        let summary = "SwiftModel lock order: taking the \(rank) lock while holding \(held.map { "\($0.rank)" }.joined(separator: " > "))"
        let addresses = Thread.callStackReturnAddresses.map(\.uintValue)
        guard mode == .trap || reported.withValueInPlace({ $0.insert(addresses).inserted }) else { return }
        let text = "\(summary)\n" + Thread.callStackSymbols.dropFirst(2).prefix(40).joined(separator: "\n") + "\nEND lock order\n"
        FileHandle.standardError.write(Data(text.utf8))
        if mode == .trap { fatalError(summary) }
    }
    #endif
}

#if canImport(ObjectiveC)

/// `NSRecursiveLock` that checks `LockOrder` before it blocks, so an inversion is named even
/// on the run where it would have deadlocked.
///
/// `@unchecked Sendable`: the only stored state is immutable, and what a thread holds is
/// kept in that thread's `threadLocals`.
final class OrderedRecursiveLock: NSRecursiveLock, @unchecked Sendable {
    let rank: LockRank

    init(rank: LockRank) {
        self.rank = rank
        super.init()
    }

    override func lock() {
        willAcquire()
        super.lock()
        didAcquire()
    }

    // These two give up instead of deadlocking, so they aren't checked. What they take is recorded.
    override func `try`() -> Bool {
        guard super.try() else { return false }
        didAcquire()
        return true
    }

    override func lock(before limit: Date) -> Bool {
        guard super.lock(before: limit) else { return false }
        didAcquire()
        return true
    }

    override func unlock() {
        let tl = threadLocals
        let id = ObjectIdentifier(self)
        if let index = tl.heldLocks.lastIndex(where: { $0.id == id }) {
            tl.heldLocks[index].depth -= 1
            if tl.heldLocks[index].depth == 0 { tl.heldLocks.remove(at: index) }
        }
        super.unlock()
    }

    private func willAcquire() {
        let held = threadLocals.heldLocks
        guard LockOrder.isOutOfOrder(acquiring: rank, id: ObjectIdentifier(self), holding: held) else { return }
        LockOrder.violation(acquiring: rank, holding: held)
    }

    private func didAcquire() {
        let tl = threadLocals
        let id = ObjectIdentifier(self)
        if let index = tl.heldLocks.lastIndex(where: { $0.id == id }) {
            tl.heldLocks[index].depth += 1
        } else {
            tl.heldLocks.append(LockOrder.Held(id: id, rank: rank, depth: 1))
        }
    }
}
#endif
