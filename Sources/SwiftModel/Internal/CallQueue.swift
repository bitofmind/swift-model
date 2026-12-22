import Foundation
import Dependencies
import Observation
#if canImport(Dispatch)
import Dispatch
#endif
#if canImport(Synchronization)
import Synchronization
#endif

// - `BackgroundCallQueue` / `backgroundCall`: delivers Observed pipeline updates on a
//   detached cooperative-pool Task. Never touches the main thread. Supports
//   `isIdle`/`waitUntilIdle()`/`waitForCurrentItems()` for the test assert loop.

// MARK: - Shared State

/// Coalesced main-registrar notifications — the pending set behind
/// `MainCallQueue.notifyRegistrar`. Main queue only; always empty on
/// `BackgroundCallQueue`.
///
/// One entry per distinct (context, observer key path) written since the last
/// drain, in first-insertion order. `keys` is the dedup index, `fires` the
/// ordered `willSet`+`didSet` closures, and `deliverAt` the index in
/// `CallQueueState.calls` at which the whole bundle is delivered — the position
/// the *first* pair of this cycle was enqueued at (see `runBatch`).
private struct RegistrarBundle: Sendable {
    struct Key: Hashable, Sendable {
        let contextID: UInt
        let keyPathID: ObjectIdentifier
    }
    var keys: Set<Key> = []
    var fires: [@Sendable () -> Void] = []
    var deliverAt: Int? = nil
    var isEmpty: Bool { fires.isEmpty }
}

/// Internal queue state shared by both call-queue types.
private struct CallQueueState {
    var task: Task<(), Never>
    var calls: [@Sendable () -> Void]
    /// One-shot callbacks fired when the task goes idle (after all calls drain and yield).
    var onIdleCallbacks: [@Sendable () -> Void] = []
    /// Coalesced main-registrar pairs (main queue only).
    var registrarBundle = RegistrarBundle()

    var hasWork: Bool { !calls.isEmpty || !registrarBundle.isEmpty }

    /// Removes and returns everything queued, leaving the state alive but empty.
    mutating func takeAll() -> (calls: [@Sendable () -> Void], bundle: RegistrarBundle) {
        let out = (calls, registrarBundle)
        calls.removeAll()
        registrarBundle = RegistrarBundle()
        return out
    }
}

/// Runs one drained batch of the main queue: general closures in FIFO order, with
/// the coalesced registrar bundle delivered at the position the first pair of the
/// cycle was enqueued at.
///
/// **Ordering decision.** A pair that joined the bundle *after* some general
/// closure was enqueued is delivered *before* that closure — earlier than strict
/// FIFO would. That is safe because the pair is only ever enqueued after its
/// mutation has been written back (see `Context.finishWrite`): by the
/// time anything on this queue runs, every state change the bundle describes is
/// already visible, so no closure can observe a stale value by running after the
/// pair instead of before it. Delivering the bundle any later (e.g. at the
/// *last* pair's position) would instead delay the first pair's notification
/// behind unrelated work. The reverse direction is unchanged: a general closure
/// enqueued before the first pair still runs before the bundle, and
/// `waitForCurrentItems` (a general closure) still resumes only after every
/// pair that preceded it.
private func runBatch(_ calls: [@Sendable () -> Void], bundle: RegistrarBundle) {
    guard let at = bundle.deliverAt else {
        for call in calls { call() }
        return
    }
    for call in calls[..<at] { call() }
    for fire in bundle.fires { fire() }
    for call in calls[at...] { call() }
}

// MARK: - Pending-work flag

/// Lock-free "is anything queued?" hint for `MainCallQueue.drainIfOnMain()`.
///
/// Every main-thread write calls `drainIfOnMain()` to flush notifications that
/// background writers may have bridged over since the last flush. Almost always
/// there are none, and taking the `LockedValue` lock just to find an empty
/// queue was ~10 % of a single-threaded write. The flag lets that common case
/// return after one atomic load.
///
/// It is a *hint*, so it needs no ordering relative to the queue contents: it is
/// set inside the same critical section that appends, and cleared inside the
/// one that takes the batch, so it can only ever be stale in the direction of
/// "false while an enqueue is in flight" — and that enqueue spawns / feeds the
/// `@MainActor` drain task, which is the delivery guarantee. `drainIfOnMain()`
/// is purely an opportunistic early flush.
///
/// `Synchronization.Atomic` needs a macOS 15 / iOS 18 runtime; on older Apple
/// OSes we fall back to a locked flag (no worse than before this existed).
private protocol PendingWorkFlag: AnyObject, Sendable {
    func load() -> Bool
    func store(_ value: Bool)
}

#if canImport(Synchronization)
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
private final class AtomicPendingWorkFlag: PendingWorkFlag {
    private let flag = Atomic<Bool>(false)
    func load() -> Bool { flag.load(ordering: .acquiring) }
    func store(_ value: Bool) { flag.store(value, ordering: .releasing) }
}
#endif

private final class LockedPendingWorkFlag: PendingWorkFlag, @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func load() -> Bool { lock { flag } }
    func store(_ value: Bool) { lock { flag = value } }
}

private func makePendingWorkFlag() -> any PendingWorkFlag {
    #if canImport(Synchronization)
    if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) {
        return AtomicPendingWorkFlag()
    }
    #endif
    return LockedPendingWorkFlag()
}

// MARK: - Drain loops

/// Drain loop for `MainCallQueue`. Runs on `@MainActor` until the queue is empty,
/// then cancels the task and fires idle callbacks.
@MainActor
private func mainCallQueueDrainLoop(
    state: LockedValue<CallQueueState?>,
    progress: LockedValue<UInt64>,
    pending: any PendingWorkFlag
) async {
    while !Task.isCancelled {
        let (batch, bundle, onIdle): ([@Sendable () -> Void], RegistrarBundle, [@Sendable () -> Void]) = state.withValue {
            guard $0 != nil else { return ([], RegistrarBundle(), []) }
            if !$0!.hasWork {
                $0!.task.cancel()
                let idle = $0!.onIdleCallbacks
                $0 = nil
                return ([], RegistrarBundle(), idle)
            }
            pending.store(false)
            let (batch, bundle) = $0!.takeAll()
            return (batch, bundle, [])
        }
        for f in onIdle { f() }
        guard !batch.isEmpty || !bundle.isEmpty else { break }
        runBatch(batch, bundle: bundle)
        progress.setValue(monotonicNanoseconds())
        await Task.yield()
    }
}

/// Task-based drain for `BackgroundCallQueue`.
///
/// Earlier iterations dispatched drains through `DispatchQueue.global(.userInitiated)`
/// to mask a heap-use-after-free in `AnyContext.onRemoval` — see commit a9e240b.
/// The actual race (cross-hierarchy `removeParent` not acquiring `self.lock`) is now
/// fixed at the source in `AnyContext.removeParent`/`addParent`, so the drain can go
/// back to a simple cooperative-pool Task.
///
/// Bonus: per-test `BackgroundCallQueue` drains no longer all compete for
/// `DispatchQueue.global(.userInitiated)`'s bounded kernel pool, removing a
/// shared-resource contention bottleneck under parallel test load.
private func backgroundCallQueueDrainLoop(state: LockedValue<CallQueueState?>, progress: LockedValue<UInt64>, testExecutorBox: (any Sendable)?) async {
    while !Task.isCancelled {
        let (batch, onIdle): ([@Sendable () -> Void], [@Sendable () -> Void]) = state.withValue {
            guard $0 != nil else { return ([], []) }
            if $0!.calls.isEmpty {
                $0!.task.cancel()
                let idle = $0!.onIdleCallbacks
                $0 = nil
                return ([], idle)
            }
            let batch = $0!.calls
            $0!.calls.removeAll()
            return (batch, [])
        }
        for f in onIdle { f() }
        guard !batch.isEmpty else { break }
        if let testExecutorBox {
            _TestExecutorBox.$current.withValue(testExecutorBox) {
                _GlobalJobRouting.$bypass.withValue(false) {
                    for call in batch { call() }
                }
            }
        } else {
            for call in batch { call() }
        }
        progress.setValue(monotonicNanoseconds())
        await Task.yield()
    }
}

// MARK: - Shared idle/wait helpers (used by both queue types)

/// Schedules `body` to fire at the absolute monotonic deadline (or
/// immediately if the deadline is already in the past). Returns a
/// cancel handle. Cancelling before the deadline *usually* prevents the
/// callback, but a fire already in flight (expired entries are extracted
/// from the scheduler's pending set before their callbacks run — and
/// `.deferential` callbacks may then wait on the `.background` queue) can
/// still invoke it after cancel returns. Callers MUST tolerate a
/// post-cancel invocation with their own once-guard (every in-tree
/// consumer does). Idempotent — cancel after fire is a no-op.
///
/// Routed through `GlobalTickScheduler` on platforms that have
/// `Dispatch` so all test-infrastructure deadlines share one ticker.
/// Falls back to `Task.detached { Task.sleep }` on platforms without
/// Dispatch (WASI), where the cancel handle is a no-op.
///
/// **History**: a previous iteration of this code routed deadlines
/// through GTS but **discarded the cancel handle** — entries piled up
/// in `GTS.pending` until their original deadline elapsed, and an
/// observed ~3 % hang in x100 stress was attributed to that
/// accumulation pressure. The current implementation cancels the GTS
/// entry as soon as the wait resolves via any other path (idle
/// callback, cancellation), so `pending` only contains entries that
/// genuinely need their deadline to fire.
@discardableResult
func scheduleAfter(deadline: UInt64, _ body: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
    #if canImport(Dispatch)
    return GlobalTickScheduler.shared.schedule(deadlineNs: deadline, callback: body)
    #else
    let cancelled = LockedValue(false)
    Task.detached {
        let nowNs = UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        let delayNs = deadline > nowNs ? deadline - nowNs : 0
        try? await Task.sleep(nanoseconds: delayNs)
        if !cancelled.value { body() }
    }
    return { cancelled.setValue(true) }
    #endif
}

private func callQueueIsIdle(_ state: LockedValue<CallQueueState?>) -> Bool {
    state.value == nil
}

private func callQueueWaitUntilIdle(_ state: LockedValue<CallQueueState?>, deadline: UInt64 = .max) async {
    await callQueueWait(state: state, deadline: deadline) { s, callback in
        s.onIdleCallbacks.append(callback)
    }
}


private func callQueueWaitForCurrentItems(_ state: LockedValue<CallQueueState?>, deadline: UInt64) async {
    await callQueueWait(state: state, deadline: deadline) { s, callback in
        s.calls.append(callback)
    }
}

/// Shared implementation of `waitUntilIdle` and `waitForCurrentItems`.
///
/// The two functions differ only in where they enqueue the resumption
/// callback inside `CallQueueState` — onIdleCallbacks (fires when the
/// queue drains to empty) vs `calls` (fires when its position in the
/// queue is reached). Everything else — the deadline-timer plumbing,
/// the cancellation-aware continuation, the at-most-once resolve race
/// against deadline / queue / cancel — is identical, and bug-fix-once
/// is easier than duplicate.
///
/// Resolution paths (whichever fires first wins; the others find
/// `resumed == true` and no-op):
///   • queue-side callback (registered via `appendCallback`)
///   • deadline timer (registered via GTS through `scheduleAfter`)
///   • Task cancellation (`onCancel` handler)
///
/// **Race window for `contSlot`**: must be assigned INSIDE the same
/// `state.withValue` critical section that appends the queue callback.
/// If set after releasing `state`'s lock, the drain could fire our
/// callback (which would see `contSlot == nil` and no-op) before we
/// set it — the continuation then leaks with no one to resume it.
/// Latent bug observable under heavy parallel load. Inside the lock,
/// the drain can't run our callback because it must take the same
/// lock to dequeue.
///
/// **Cancel-on-resolve**: when any path resolves, the GTS timer entry
/// is cancelled inside the same `resumed.withValue` block. This is
/// safe (no lock-ordering deadlock): GTS callbacks are invoked OUTSIDE
/// the GTS internal lock, and `GTS.cancel(id)` only briefly acquires
/// that lock to remove the entry — no thread acquires GTS's lock then
/// `resumed`'s. Without cancel-on-resolve, the GTS `pending` list
/// would accumulate stale entries up to each entry's original
/// deadline, which a previous migration attempt correlated with a ~3 %
/// hang under x100 stress.
private func callQueueWait(
    state: LockedValue<CallQueueState?>,
    deadline: UInt64,
    appendCallback: @Sendable @escaping (inout CallQueueState, @escaping @Sendable () -> Void) -> Void
) async {
    let resumed = LockedValue(false)
    let contSlot = LockedValue<CheckedContinuation<Void, Never>?>(nil)
    let timerCancel = LockedValue<(@Sendable () -> Void)?>(nil)

    @Sendable func resolve() {
        let toResume: CheckedContinuation<Void, Never>? = resumed.withValue { r in
            guard !r else { return nil }
            r = true
            // Cancel the GTS timer entry now that we're resolving via
            // some other path; otherwise the entry lingers in
            // `GTS.pending` until its deadline fires.
            timerCancel.value?()
            timerCancel.setValue(nil)
            return contSlot.withValue { slot -> CheckedContinuation<Void, Never>? in
                let c = slot
                slot = nil
                return c
            }
        }
        toResume?.resume()
    }

    await withTaskCancellationHandler {
        await withCheckedContinuation { cont in
            let shouldResume = state.withValue { s -> Bool in
                if s != nil {
                    contSlot.setValue(cont)
                    appendCallback(&s!, resolve)
                    return false
                }
                return true
            }
            if shouldResume {
                cont.resume()
                return
            }
            if deadline < .max {
                let cancel = scheduleAfter(deadline: deadline, resolve)
                // Race-tolerant: if `resolve()` already fired between
                // schedule and now (deadline already past, or queue
                // callback / cancellation raced us), cancelling here is
                // a no-op. If not, storing the cancel handle lets
                // future `resolve()` calls release the entry.
                let stillNeedsHandle = resumed.withValue { r -> Bool in
                    if r {
                        return false
                    }
                    timerCancel.setValue(cancel)
                    return true
                }
                if !stillNeedsHandle {
                    cancel()
                }
            }
        }
    } onCancel: {
        resolve()
    }
}

// MARK: - MainCallQueue

/// Delivers SwiftUI ObservationRegistrar notifications on the main actor.
///
/// Fast-paths when already on the main thread by calling the callback directly instead of
/// enqueuing. Use `drain()`/`drainIfOnMain()` for a synchronous flush from main-thread
/// code paths (e.g. after a model write, to flush any notifications enqueued from a
/// background thread before this call).
struct MainCallQueue: @unchecked Sendable {
    private let state = LockedValue<CallQueueState?>(nil)
    /// Monotonic-ns of the most recent processed batch — a "this queue is
    /// making progress" signal for the `.modelTesting` trait's inactivity
    /// watchdog (a test parked waiting on a slow main drain is progressing,
    /// not stalled). Stamped once per drained batch, so the production cost
    /// is one locked store per drain cycle, not per item.
    private let progress = LockedValue<UInt64>(0)
    /// See `PendingWorkFlag`. Set under `state`'s lock whenever something is
    /// appended; cleared under it whenever a batch is taken.
    private let pending = makePendingWorkFlag()

    /// Monotonic-ns of the last drained batch; `0` if nothing was ever drained.
    var lastProgressNs: UInt64 { progress.value }

    /// Number of queued items (general closures + coalesced registrar pairs)
    /// awaiting delivery. Diagnostics / benchmarks only.
    var pendingCount: Int {
        state.withValue { ($0?.calls.count ?? 0) + ($0?.registrarBundle.fires.count ?? 0) }
    }

    // MARK: Enqueue

    /// Enqueues `callback` for delivery on the main actor.
    ///
    /// If already on the main thread, `callback` is executed immediately (fast-path).
    /// Otherwise it is enqueued and a `@MainActor` drain task is spawned if one is not
    /// already running.
    func callAsFunction(_ callback: @escaping @Sendable () -> Void) {
        guard !isOnMainThread else {
            callback()
            return
        }
        state.withValueInPlace {
            if $0 == nil {
                $0 = makeState(calls: [callback])
            } else {
                $0!.calls.append(callback)
            }
            pending.store(true)
        }
    }

    /// Delivers a main-registrar `willSet`/`didSet` pair for one (context, property).
    ///
    /// On the main thread the pair fires inline, exactly like the closure form.
    /// Off the main thread it is **coalesced**: at most one pair per
    /// (`contextID`, `keyPath` identity) is queued between drains, and repeats
    /// are dropped at enqueue time — no closure allocation, no array growth. The
    /// queue is therefore bounded by the number of distinct (context, property)
    /// pairs written between drains, not by the number of writes, even when the
    /// main thread is busy. (Before this, a burst of 100 k off-main writes to one
    /// property with the main thread blocked queued 100 k closures and spent
    /// ~184 µs per write copying the growing array.)
    ///
    /// **Why collapsing repeats is semantically safe.** Apple's observation is
    /// one-shot per registration: `withObservationTracking`'s `onChange` fires on
    /// the first `willSet` of any tracked key path and the registration is then
    /// gone, so N pairs for the same key path can only ever fire a given
    /// registration once — the second through N-th are no-ops for it. The only
    /// registrations the dropped pairs could have reached are ones made *after*
    /// the first pair fired (e.g. an `onChange` that synchronously re-observes).
    /// Such a registration reads the model when it is made, and because every
    /// coalesced write was applied *before* its pair was enqueued (the pair is
    /// built after the write-back — under the context lock on the batched path,
    /// just after its release otherwise), that read already
    /// sees the state of every write in the bundle. A further notification would
    /// report no change it has not already observed. The same argument is what
    /// makes the off-main "bundle after the mutation" ordering in
    /// `Context.finishWrite` sound in the first place.
    ///
    /// Keyed by key-path *identity*: the observer key paths are cached per
    /// (context, property) (`_stateObserverKP`), so the same object arrives on
    /// every write of a property, and each queued pair retains its key path, so
    /// the identity cannot be recycled while the entry is pending. A caller that
    /// passes a fresh key-path object per write simply does not coalesce — still
    /// correct, just bounded by writes like the closure form.
    @available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *)
    func notifyRegistrar<State>(
        _ registrar: ObservationRegistrar,
        contextID: UInt,
        keyPath: KeyPath<_StateObserver<State>, AnyHashable>
    ) {
        guard !isOnMainThread else {
            let observer = _StateObserver<State>()
            registrar.willSet(observer, keyPath: keyPath)
            registrar.didSet(observer, keyPath: keyPath)
            return
        }
        let key = RegistrarBundle.Key(contextID: contextID, keyPathID: ObjectIdentifier(keyPath))
        nonisolated(unsafe) let keyPath = keyPath
        state.withValueInPlace {
            if $0 == nil {
                $0 = makeState(calls: [])
            }
            guard $0!.registrarBundle.keys.insert(key).inserted else { return }
            if $0!.registrarBundle.deliverAt == nil {
                $0!.registrarBundle.deliverAt = $0!.calls.count
            }
            $0!.registrarBundle.fires.append {
                let observer = _StateObserver<State>()
                registrar.willSet(observer, keyPath: keyPath)
                registrar.didSet(observer, keyPath: keyPath)
            }
            pending.store(true)
        }
    }

    /// Fresh state with its `@MainActor` drain task. Call under `state`'s lock.
    private func makeState(calls: [@Sendable () -> Void]) -> CallQueueState {
        CallQueueState(task: Task(priority: .userInitiated) { @MainActor in
            await mainCallQueueDrainLoop(state: self.state, progress: self.progress, pending: self.pending)
        }, calls: calls)
    }

    // MARK: Drain (main-thread synchronous flush)

    /// Synchronously drains all pending callbacks on the main thread.
    ///
    /// This flushes any notifications that were enqueued from a background thread and are
    /// waiting for the main actor. Must only be called from the main thread.
    func drain() {
        let (calls, bundle): ([@Sendable () -> Void], RegistrarBundle) = state.withValue {
            guard $0 != nil else { return ([], RegistrarBundle()) }
            pending.store(false)
            return $0!.takeAll()
        }
        guard !calls.isEmpty || !bundle.isEmpty else { return }
        MainActor.assumeIsolated {
            runBatch(calls, bundle: bundle)
        }
        progress.setValue(monotonicNanoseconds())
    }

    /// Drains pending callbacks if currently on the main thread; no-op otherwise.
    ///
    /// Checks the lock-free `pending` hint first: with nothing queued (the common
    /// case on every main-thread write) this returns without touching the lock
    /// or asking for the current thread.
    func drainIfOnMain() {
        guard pending.load(), isOnMainThread else { return }
        drain()
    }

    // MARK: Idle

    /// True when no drain task is currently running.
    var isIdle: Bool { callQueueIsIdle(state) }

    /// Suspends until the drain task goes idle (all calls flushed).
    /// Pass a `deadline` (absolute uptime nanoseconds) to bound the wait; defaults to `.max` (unbounded).
    func waitUntilIdle(deadline: UInt64 = .max) async {
        await callQueueWaitUntilIdle(state, deadline: deadline)
    }

    /// Suspends until all items currently in the queue have been processed, or the deadline passes.
    func waitForCurrentItems(deadline: UInt64 = .max) async {
        let pending = self.pending
        await callQueueWait(state: state, deadline: deadline) { s, callback in
            s.calls.append(callback)
            pending.store(true)
        }
    }

}

// MARK: - BackgroundCallQueue

/// Delivers Observed pipeline updates on a detached cooperative-pool Task.
struct BackgroundCallQueue: @unchecked Sendable {
    private let state = LockedValue<CallQueueState?>(nil)
    /// The `.modelTesting` drain executor box of the test that owns this queue, if any.
    /// Each delivered call runs with it as `_TestExecutorBox.current`, so that tasks the
    /// call wakes (e.g. an `Observed` consumer inside a third-party operator's own
    /// `Task`) are attributed to the test by `GlobalJobRouting.swift`. The drain task's
    /// own jobs are not routed: the drive tracks this queue itself (`isIdle`), and
    /// counting its jobs as executor work kept `expect`'s global-quiescence fail gate
    /// busy for the whole run.
    var testExecutorBox: (any Sendable)? = nil
    /// See `MainCallQueue.progress` — same progress signal, per drained batch.
    private let progress = LockedValue<UInt64>(0)

    /// Monotonic-ns of the last drained batch; `0` if nothing was ever drained.
    var lastProgressNs: UInt64 { progress.value }

    // MARK: Enqueue

    /// Enqueues `callback`. Starts a drain if the queue was idle.
    func callAsFunction(_ callback: @escaping @Sendable () -> Void) {
        state.withValueInPlace {
            if $0 == nil {
                let box = testExecutorBox
                $0 = CallQueueState(task: _GlobalJobRouting.$bypass.withValue(true) {
                    Task.detached(priority: .userInitiated) {
                        await _GlobalJobRouting.$bypass.withValue(true) {
                            await backgroundCallQueueDrainLoop(state: self.state, progress: self.progress, testExecutorBox: box)
                        }
                    }
                }, calls: [callback])
            } else {
                $0!.calls.append(callback)
            }
        }
    }

    // MARK: Idle

    /// True when no drain task is currently running.
    var isIdle: Bool { callQueueIsIdle(state) }

    /// Suspends until the drain task goes idle (all calls flushed).
    /// Pass a `deadline` (absolute uptime nanoseconds) to bound the wait; defaults to `.max` (unbounded).
    func waitUntilIdle(deadline: UInt64 = .max) async {
        await callQueueWaitUntilIdle(state, deadline: deadline)
    }

    /// Suspends until all items currently in the queue have been processed, or the deadline passes.
    func waitForCurrentItems(deadline: UInt64 = .max) async {
        await callQueueWaitForCurrentItems(state, deadline: deadline)
    }

    /// Observe the next idle transition.
    ///
    /// If the queue is currently idle, `callback` fires **immediately** on
    /// the calling thread before this method returns. If the queue is
    /// currently busy, `callback` fires once when the drain finishes the
    /// last enqueued item and transitions to idle — the same firing point
    /// as `waitUntilIdle()`'s wake-up.
    ///
    /// **One-shot**: the callback fires at most once per `onIdle` call.
    /// Subsequent idle transitions are not delivered — re-register if you
    /// need to observe again.
    ///
    /// **Cancellation**: the returned closure cancels the registration.
    /// Idempotent: cancelling after the callback has fired (or after a
    /// previous cancel) is a no-op. Cancellation racing with firing is
    /// safe — the callback runs **at most once**.
    ///
    /// This is the building block `TestAccess.awaitSettled` uses to
    /// detect "all bg pipeline work has drained" without polling. It
    /// covers the case where a memoize `performUpdate` runs but is
    /// silent — no `didModify` fires (value unchanged via `isSame`), so
    /// the wait observer would not otherwise learn the work has
    /// completed.
    ///
    /// Thread-safety: callable from any thread.
    @discardableResult
    func onIdle(_ callback: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let fired = LockedValue(false)
        // Wrap so a late cancel can still no-op the firing, and a late
        // fire can't run twice.
        let wrapped: @Sendable () -> Void = {
            let shouldFire = fired.withValue { f -> Bool in
                guard !f else { return false }
                f = true
                return true
            }
            if shouldFire { callback() }
        }

        let fireImmediately = state.withValue { s -> Bool in
            if s == nil { return true }
            s!.onIdleCallbacks.append(wrapped)
            return false
        }
        if fireImmediately {
            wrapped()
            // Cancel is a no-op — already fired.
            return {}
        }
        // Cancel: flip `fired` so the queued wrapper sees it and no-ops
        // when the drain finally fires onIdleCallbacks. The wrapper
        // closure remains in `onIdleCallbacks` until the drain consumes
        // it on the next idle transition — acceptable; idle transitions
        // happen frequently in active tests.
        return {
            fired.withValue { $0 = true }
        }
    }

}

/// Returns the current monotonic time in nanoseconds, used for deadline arithmetic.
/// On platforms with `libdispatch`, uses `DispatchTime`; on WASM falls back to
/// `ProcessInfo.systemUptime`.
private func monotonicNanoseconds() -> UInt64 {
    #if canImport(Dispatch)
    return DispatchTime.now().uptimeNanoseconds
    #else
    return UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
    #endif
}

// MARK: - Global instances

/// Delivers SwiftUI ObservationRegistrar notifications on the main actor.
/// Fast-paths when already on the main thread (calls directly without enqueuing).
/// Use `drain()`/`drainIfOnMain()` for synchronous flush from main-thread code paths.
let mainCall = MainCallQueue()

/// Global fallback when no test-local queue is active.
private let _globalBackgroundCallQueue = BackgroundCallQueue()

/// Task-local override for `backgroundCall`. Set by `.modelTesting`'s `provideScope` so
/// each test runs against its own isolated queue — parallel tests cannot observe each
/// other's in-flight `Observed` updates.
enum _BackgroundCallLocals {
    @TaskLocal static var queue: BackgroundCallQueue? = nil
}

/// Delivers Observed pipeline updates on a background thread.
/// Use `isIdle`/`waitUntilIdle()` in tests to wait for the pipeline to settle.
/// Inside a `.modelTesting` test scope the task-local queue is returned, providing
/// per-test isolation; outside tests the global singleton is used.
var backgroundCall: BackgroundCallQueue {
    _BackgroundCallLocals.queue ?? _driverQueue(of: _TestExecutorBox.current) ?? _globalBackgroundCallQueue
}

/// EXPERIMENT: the queue of the `ModelDriver` that owns the executor, if one does.
func _driverQueue(of box: (any Sendable)?) -> BackgroundCallQueue? {
    #if canImport(Dispatch)
    if let box, #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) {
        return (box as? _DrainTestExecutor)?.driverQueue.value
    }
    #endif
    return nil
}

// MARK: - Batched observation updates

/// Defers `ObservationRegistrar` `willSet`/`didSet` notifications during bulk writes.
///
/// Within the `body` closure, every call to `invokeDidModify` that would normally fire
/// registrar notifications inline instead appends those notifications to a thread-local
/// pending list. When `body` returns, all deferred notifications fire in order, followed
/// by a single `mainCall.drainIfOnMain()`.
///
/// `activeAccess` (`TestAccess`/`AccessCollector`) callbacks still fire per-write as usual —
/// only the registrar notifications are deferred.
///
/// Nesting is handled correctly: if a `withBatchedUpdates` scope is already active on this
/// thread, the inner call simply runs `body` directly without creating a second batch.
func _withBatchedUpdates<T>(_ mainCallQueue: MainCallQueue = mainCall, _ body: () throws -> T) rethrows -> T {
    guard threadLocals.pendingObservationNotifications == nil else {
        return try body()
    }
    threadLocals.pendingObservationNotifications = []
    defer {
        let pending = threadLocals.pendingObservationNotifications!
        threadLocals.pendingObservationNotifications = nil
        for notification in pending { notification() }
        // Drain pending main-thread observation work. Non-Apple platforms never enqueue to
        // `mainCallQueue` (every context has `useMainThreadObservation == false`), so the
        // drain is pure overhead there — skip it. `drainIfOnMain` is otherwise a no-op when
        // off the main thread or when the queue is empty, but eliding the call eliminates a
        // redundant `Thread.isMainThread` syscall on Linux/Android/WASM.
        #if canImport(Darwin)
        mainCallQueue.drainIfOnMain()
        #endif
    }
    return try body()
}
