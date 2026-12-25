import Foundation
import ConcurrencyExtras
#if canImport(Dispatch)
import Dispatch
#endif
#if canImport(Synchronization)
import Synchronization
#endif

// MARK: - Executor-drain quiescence (primary resolution for expect/settle/waitUntil)
//
// The durable fix for `.modelTesting` load-flakiness (see
// Docs/Contributing/TestDeterminismHistory.md). Under `.modelTesting`, model tasks
// run on a per-test harness executor; the wait verbs resolve on the EXECUTOR
// DRAIN FIXPOINT — a load-independent, non-starvable "the model is quiescent"
// signal — rather than a wall-clock budget or a `.background`-QoS quiet-check
// (which macOS starves under parallel load — the disease this replaces).
//
// Semantics (the contract):
//   • pass the instant the target is met (reactive `_noteActivity`, as before);
//   • for `expect`/`waitUntil`: fail the instant the model is QUIESCENT with the
//     target still unmet (fast interactively; "as long as necessary" under load);
//   • `settle`: succeed when quiescent;
//   • the wall clock is only a generous deadlock watchdog (`_executorHangNs`).
//
// "Quiescent" = a STABLE fixpoint: executor has no ready jobs AND bg pump idle
// AND MainActor queue idle AND no task pending its first run — observed across
// two consecutive checks (a task suspended mid-`await` re-enqueues between
// checks, so a single idle instant is not trusted; this 2-consecutive gate is
// what iteration 3 proved prevents premature fixpoints).

/// Per-test harness executor box (task-local), set by the `.modelTesting` scope.
/// `(any Sendable)?` so the declaration compiles where `TaskExecutor` is
/// unavailable (macOS < 15, WASM); readers downcast under `if #available`.
enum _TestExecutorBox {
    @TaskLocal static var current: (any Sendable)?
}

/// Outcome of `_driveToStableFixpoint` — see its doc comment.
enum _DriveFixpointOutcome: Sendable, Equatable {
    case reached
    /// One reactive call-site accumulated `fires` deliveries since the wait
    /// began and was still firing — unbounded same-site work (feedback loop /
    /// non-`isSame` source). Evidence-based: judged on work done, not time.
    case runaway(site: FileAndLine, fires: Int)
    /// One model task's call-site started or resumed `resumes` times since the wait
    /// began and was still resuming: a task looping without end (typically a timer
    /// loop on a clock that returns at once). Evidence-based, like `.runaway`.
    case runawayTask(site: FileAndLine, resumes: Int)
    /// Cancelled (the canceller owns the report), or the last-resort
    /// termination ceiling elapsed.
    case gaveUp
}

/// Absolute backstop for `waitUntil` under the drive (see
/// `WaitUntilCallback.swift`): the case its inactivity window structurally
/// cannot catch is an executor that stays continuously active while the
/// polled condition never becomes true. Scaled by `SWIFT_MODEL_TIMEOUT_SCALE`
/// so the ordering is scale-invariant: above the trait cap's inactivity
/// window (30×scale — a busy test hasn't tripped that) and below the trait's
/// absolute ceiling (300×scale — so a never-true `waitUntil` fails via the
/// catchable `WaitUntilTimeoutError`, absorbable by `withKnownIssue`, before
/// the trait's uncatchable `_TestTimeoutError` tears the test down).
func _executorHangWindowNs() -> UInt64 {
    UInt64(120_000_000_000 * ModelTestingTraitOptions.timeoutScale)   // 120 s × scale
}

/// Last-resort termination ceiling for the drive loop — NOT a failure
/// discriminator. The drive judges a wait on **evidence**, never wall-clock:
/// it resolves at the model's fixpoint however long that takes, and fails
/// early only on the runaway-fire bound (unbounded same-site reactive work —
/// see `_settleRunawayFireBound`). This deadline exists purely so a wait whose
/// evidence never arrives (a deadlocked drain, a non-reactive `while true`
/// writer) still terminates in contexts the trait cap doesn't cover
/// (`withModelTesting` installs the drive but no cap). Derived from the trait
/// cap's own constants, past the 2× its absolute ceiling that ends a test in real time, so wherever the trait IS
/// present, its more specific inactivity-watchdog / ceiling diagnostics always
/// fire first and cancel this wait (which settle reports silently — the trait
/// already did).
func _driveCeilingDeadlineNs() -> UInt64 {
    let ceilingSeconds = ModelTestingTraitOptions.testWallClockSeconds
        * Double(3 * ModelTestingTraitOptions.absoluteCeilingMultiple)
    return _drainMonotonicNs() &+ UInt64(ceilingSeconds * 1_000_000_000)
}

private final class _GTSSleepState: @unchecked Sendable {
    var cont: CheckedContinuation<Void, Never>?
    var cancel: (@Sendable () -> Void)?
    var done = false
}

/// Process-wide executor-activity snapshot across ALL per-test drain executors,
/// used by `expect`'s GLOBAL-quiescence fail-gate. `(0, 0)` where unavailable.
func _DrainTestExecutorGlobalSnapshot() -> (outstanding: Int, sinceActivityNs: UInt64) {
    #if canImport(Dispatch)
    if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) {
        return _DrainTestExecutor._globalSnapshot()
    }
    #endif
    return (0, 0)
}

@inline(__always) func _drainMonotonicNs() -> UInt64 {
    #if canImport(Dispatch)
    return DispatchTime.now().uptimeNanoseconds
    #else
    return UInt64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
    #endif
}

/// Build a fresh per-test executor box, or `nil` where custom task executors
/// aren't available — those keep the wall-clock wait path.
///
/// Under `.modelTesting`, the wait verbs (`settle`/`expect`/`waitUntil`) resolve
/// on a non-starvable executor-drain fixpoint instead of a wall-clock budget.
/// This is **unconditional** wherever it can run — macOS 15+ / iOS 18+ /
/// Linux-Swift-6 (custom `TaskExecutor` needs the Swift 6 runtime). There is no
/// opt-out: the drive is the validated default, not an experiment.
///
/// The wall-clock path is NOT a toggle — it survives only as the automatic
/// fallback for test HOSTS that can't run the drive: pre-macOS-15 / pre-iOS-18
/// (e.g. an older simulator), older Swift on Linux, and WASM (no `Dispatch` at
/// all). The `#available` / `#if canImport(Dispatch)` checks select it; nothing
/// else does. (To compare the two paths, check out the pre-removal history — the
/// `SWIFT_MODEL_EXPERIMENTAL_DRAIN` env var and the `drain=0` CI rows lived there.)
func _makeTestExecutorBox() -> (any Sendable)? {
    #if canImport(Dispatch)
    if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) {
        _ensureGlobalJobRouting()
        return _DrainTestExecutor(enclosing: _TestExecutorBox.current as? _DrainTestExecutor)
    }
    #endif
    return nil
}

/// Ends a test executor box made by `_makeTestExecutorBox`, once its test or scope has
/// finished: see `_DrainTestExecutor.retire()`.
func _retireTestExecutorBox(_ box: (any Sendable)?) {
    #if canImport(Dispatch)
    if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) {
        (box as? _DrainTestExecutor)?.retire()
    }
    #endif
}

/// Records the calling task as the test body of the test executor box, so global-job
/// routing leaves its jobs alone: see `_DrainTestExecutor.isTestBodyJob`.
func _markTestBodyTask(of box: (any Sendable)?) {
    #if canImport(Dispatch)
    if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *),
       let exec = box as? _DrainTestExecutor {
        withUnsafeCurrentTask { task in
            guard let task else { return }
            exec.setTestBodyTask(unsafeBitCast(task, to: UInt.self))
        }
    }
    #endif
}

#if canImport(Dispatch)
/// ONE process-wide concurrent queue backs every per-test executor — a per-test
/// `.concurrent` queue would explode GCD's worker pool under full-parallel test
/// runs. Each executor keeps its own `outstanding` counter, so per-test
/// quiescence detection stays isolated.
///
/// `.userInitiated` on Apple OS 27 and later, above the cooperative pool's default QoS.
/// GCD gives a concurrent queue a thread only while its QoS level has a CPU to spare. At
/// the default QoS the cooperative pool, whose width is the core count, takes them all
/// whenever the test bodies are CPU-busy, and the queue got no thread at all: thousands of
/// model jobs sat for tens of seconds with none running, and every `settle`/teardown in the
/// process waited until the test bodies finished (a downstream app's tests, sampled).
///
/// Only on runtimes where a task resuming from `Task.yield` re-enqueues straight onto its
/// preferred executor. Older Swift runtimes enqueue every `yield` and `sleep` resume on the
/// global executor (the cooperative pool), which then hops the job to the task executor:
/// a known runtime bug, swiftlang/swift#74395. The drive can't see that hop, so the 30 ms
/// grace has to cover it. With this queue above the pool, the hop outlasted the grace on
/// macOS 15, and `settle()` returned with children mid-chain
/// (`settleIsLoadIndependentAcrossChildTasks` under TSan on CI).
///
/// The gate is on the OS because on Apple platforms the concurrency runtime ships with the
/// OS, not the binary: a test built with Swift 6.4 and run on macOS 15 gets macOS 15's
/// runtime, so a compile-time `#if swift(...)` would be wrong here. Measured with a probe on
/// the drain executor (2026-10): on macOS 15 every resume came from the cooperative pool; on
/// macOS 27.0.1 a `yield` resume re-enqueues from inside the running job, while `Task.sleep`
/// still resumes via the pool (as the Swift team expects; only `yield` was fixed) and a
/// continuation resumes straight from the resuming thread. #74395 reports the `yield` fix in
/// the Swift 6.2 runtime (OS 26), unconfirmed, so 26 keeps the default until measured. So
/// does Linux, where the runtime ships with the toolchain and a Swift-version check would
/// be the right gate.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
private let _sharedDrainQueue: DispatchQueue = {
    #if canImport(Darwin)
    if #available(macOS 27.0, iOS 27.0, tvOS 27.0, watchOS 27.0, *) {
        return DispatchQueue(label: "swift-model.test-drain.shared", qos: .userInitiated, attributes: .concurrent)
    }
    #endif
    return DispatchQueue(label: "swift-model.test-drain.shared", attributes: .concurrent)
}()

/// `_ServedTime`'s probe of the queue the test executors run on.
func _testDrainQueueProbe(_ done: @escaping @Sendable () -> Void) {
    if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) {
        _sharedDrainQueue.async(execute: done)
    } else {
        done()
    }
}

/// Routed global jobs run here, not on `_sharedDrainQueue`. They came from the global
/// executor, so they must compete for the CPU as they would have there: neither above the
/// cooperative pool nor starved by it.
///
/// - Above it: on `_sharedDrainQueue` (`.userInitiated` on OS 27) a test's busy loop of
///   plain tasks ran above the pool and starved every other test's work there: URLSession
///   and NIO completions, `Task.sleep` wakeups (a downstream app's tests, 1.3.4).
/// - Starved by it: an ordinary concurrent queue at default QoS gets no thread while
///   CPU-bound work fills the pool, so a routed task can't even start
///   (`settleIsNotStarvedByBusyCooperativePool`).
///
/// On Darwin this is therefore the OVERCOMMIT default-QoS root queue: it is given a thread
/// whenever it has work, whatever the pool is doing, and the kernel then time-slices those
/// threads with the pool's at equal priority. That is what every serial queue targets, but
/// `DispatchQueue` exposes no overcommit concurrent queue, so this asks libdispatch
/// directly: `dispatch_get_global_queue` with `DISPATCH_QUEUE_OVERCOMMIT` (0x2, from
/// libdispatch's private header; the concurrency runtime passes the same kind of flag for
/// its cooperative pool). It is looked up with `dlsym` because Swift marks the C function
/// unavailable. Should a future libdispatch reject the flag (it returns NULL), routed jobs
/// fall back to `_sharedDrainQueue`.
///
/// Elsewhere (Linux) the shared queue is already default QoS and Linux libdispatch has no
/// QoS-ordered thread pool, so routed jobs simply share `_sharedDrainQueue`.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
private let _routedDrainQueue: DispatchQueue = {
    #if canImport(Darwin)
    typealias GetGlobalQueue = @convention(c) (Int, UInt) -> UnsafeMutableRawPointer?
    let overcommit: UInt = 0x2
    if let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "dispatch_get_global_queue"), // RTLD_DEFAULT
       let queue = unsafeBitCast(sym, to: GetGlobalQueue.self)(Int(QOS_CLASS_DEFAULT.rawValue), overcommit),
       let dispatchQueue = Unmanaged<AnyObject>.fromOpaque(queue).takeUnretainedValue() as? DispatchQueue {
        return dispatchQueue
    }
    #endif
    return _sharedDrainQueue
}()

/// The dispatch QoS a routed job runs at: its own priority, as on the global executor,
/// but never below default.
///
/// The floor exists because the test waits on every routed job: the drive won't settle and
/// the trait's inactivity watchdog counts the test as active while one is queued. A
/// `.utility` or `.background` job would keep its QoS under `.enforceQoS`, and
/// `.background` is the throttled darwinbg tier, which a saturated machine can starve for
/// minutes. That hung a downstream app's test on a loaded CI runner: the process was idle,
/// its only queued work sat on two background threads that never ran for 180 s, and the
/// runner's per-test allowance killed it before the trait reported anything. Raising
/// low-priority work to default puts it level with the cooperative pool, never above it.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
private func _dispatchQoS(for priority: JobPriority) -> DispatchQoS {
    priority.rawValue >= TaskPriority.userInitiated.rawValue ? .userInitiated : .default
}

#if canImport(Darwin)
/// `size_t swift_task_escalate(AsyncTask *task, JobPriority newPriority)`.
private typealias _EscalateTask = @convention(thin) (UnsafeMutableRawPointer, UInt) -> UInt
private let _escalateTask: _EscalateTask? = {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_task_escalate") else { return nil } // RTLD_DEFAULT
    return unsafeBitCast(symbol, to: _EscalateTask.self)
}()
#endif

/// Raises the task of a low-priority routed job to default priority, before the job runs.
///
/// `_dispatchQoS(for:)` only covers the job being dispatched. When its task then calls
/// `Task.yield`, the runtime puts the resume on the cooperative pool's queue for the task's
/// own priority, and the enqueue hook runs only once that queue does: too late to route it.
/// For `.background` that queue can go without a thread for over a minute on a busy machine.
/// Usually the test is already awaiting the task, which raises it. But if the task reaches
/// its `yield` first, the resume is left there and the test waits on it: `TestClock.advance`
/// stood still like that (its `Task.megaYield` awaits one such task after the other) until
/// the trait failed the test for doing nothing.
///
/// Darwin only: elsewhere no queue is throttled for its priority.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
private func _raiseLowPriorityTask(of job: UnownedJob) {
    #if canImport(Darwin)
    guard job.priority.rawValue < TaskPriority.medium.rawValue, let escalate = _escalateTask else { return }
    let address = unsafeBitCast(job, to: UnsafeMutableRawPointer.self)
    // Actors enqueue jobs that aren't tasks, which must not be escalated. A job's flags follow
    // its object header (two words) and two words for the scheduler: the kind is the lowest
    // byte, 0 for a task, and the priority the next one, which tells that the layout is as
    // expected.
    let flags = address.load(fromByteOffset: 4 * MemoryLayout<UInt>.size, as: UInt32.self)
    guard flags & 0xFF == 0, UInt8(truncatingIfNeeded: flags >> 8) == job.priority.rawValue else { return }
    _ = escalate(address, UInt(TaskPriority.medium.rawValue))
    #endif
}

private let _runningExecutorKey: pthread_key_t = {
    var key = pthread_key_t()
    pthread_key_create(&key, nil)
    return key
}()

/// A job a `_DrainTestExecutor` is running. Guarded by that executor's lock, which also keeps
/// the thread alive while it is read: the job is removed under the lock before it returns.
private final class _RunningTestJob {
    let site: FileAndLine?
    // The type is spelled out for musl (static Linux), where the call returns an implicitly
    // unwrapped optional and an inferred type would be optional.
    private let thread: pthread_t = pthread_self()
    private var lastCPUNs: UInt64 = 0
    private var _lastActiveNs = _drainMonotonicNs()

    init(site: FileAndLine?) { self.site = site }

    /// When the job's thread was last seen to have used the CPU since the previous call.
    func lastActiveNs(now: UInt64) -> UInt64 {
        guard let cpuNs = _threadCPUTimeNs(thread) else { return now }   // unknown: assume active
        if cpuNs != lastCPUNs {
            lastCPUNs = cpuNs
            _lastActiveNs = now
        }
        return _lastActiveNs
    }
}

/// CPU time `thread` has used, or nil when the system won't say.
func _threadCPUTimeNs(_ thread: pthread_t) -> UInt64? {
    #if canImport(Darwin)
    var info = thread_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            thread_info(pthread_mach_thread_np(thread), thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { return nil }
    let microseconds = UInt64(info.user_time.seconds + info.system_time.seconds) * 1_000_000
        + UInt64(info.user_time.microseconds + info.system_time.microseconds)
    return microseconds * 1_000
    #else
    var clock = clockid_t()
    var time = timespec()
    guard pthread_getcpuclockid(thread, &clock) == 0, clock_gettime(clock, &time) == 0 else { return nil }
    return UInt64(time.tv_sec) * 1_000_000_000 + UInt64(time.tv_nsec)
    #endif
}

@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
final class _DrainTestExecutor: TaskExecutor, @unchecked Sendable {
    /// Set when a `ModelDriver` owns this executor: where its model's observation updates go.
    let driverQueue = LockedValue<BackgroundCallQueue?>(nil)
    private let lock = NSLock()
    private var outstanding = 0
    /// Birth time — the floor for `activityNs` so a test that hasn't yet
    /// enqueued any executor work reads "active as of now", not the epoch. (The
    /// raw timestamps below start at 0; `monotonicNs` is a large uptime value,
    /// so without this floor the inactivity watchdog would see `0 + window` as
    /// already elapsed and trip instantly.)
    private let _birthNs: UInt64 = _drainMonotonicNs()
    private var _lastEnqueueNs: UInt64 = 0
    private var _lastCompletionNs: UInt64 = 0
    /// Enqueues that arrived while a job was running. A task resuming from `Task.yield`
    /// re-enqueues from inside its own job on runtimes that keep it on its preferred
    /// executor (macOS 27); older ones (macOS 15) enqueue the resume on the global
    /// executor first, swiftlang/swift#74395. Tests use it to tell the two apart (see
    /// `_sharedDrainQueue`).
    private(set) var enqueuesWhileBusy = 0
    /// The jobs running right now, for `watchdogActivityNs`.
    private var running: [ObjectIdentifier: _RunningTestJob] = [:]
    /// Closures that fire (at most once each) when `outstanding` hits 0.
    private var idleWaiters: [(id: UInt64, fire: @Sendable () -> Void)] = []
    /// Jobs enqueued on this executor itself (model work, not routed global jobs) that
    /// have not finished, and how many have finished in total.
    private var ownOutstanding = 0
    private var ownCompleted: UInt64 = 0
    /// Low-priority routed jobs held back until this executor's own work is idle. Each
    /// records `ownCompleted` when it was held, for the progress bound below.
    private var heldLowPriority: [(heldAt: UInt64, dispatch: @Sendable () -> Void)] = []
    private var nextWaiterId: UInt64 = 0
    /// Set once the test (or `withModelTesting` scope) that owns this executor has ended.
    /// Work it leaves behind (a task that outlives its test, such as a loop in a model
    /// something else keeps alive) must not stall later tests. So from then on this
    /// executor takes no routed global jobs (`GlobalJobRouting` hands them to the global
    /// executor again) and counts none of its jobs toward the process-wide activity that
    /// `expect`'s fail-gate waits out. Before this, a busy loop leaked from one test kept
    /// that gate shut for the rest of the run, so every later unmet `expect` hung until
    /// the trait's absolute ceiling.
    private let _retired = Atomic<Bool>(false)
    /// Per-call-site job counts for model tasks (`node.task`, `forEach`, ...): how often
    /// each site's tasks were enqueued to run, i.e. started or resumed. Counted by
    /// `_ModelTaskExecutor`. A task that resumes without end within one wait is the
    /// runaway the drive fails on (`.runawayTask`); a busy loop on a clock that
    /// returns at once is the usual cause.
    private var _taskResumes: [FileAndLine: (count: Int, lastFireNs: UInt64)] = [:]
    var isRetired: Bool { _retired.load(ordering: .relaxed) }
    func retire() {
        _retired.store(true, ordering: .relaxed)
        enclosing?.lock.withLock { enclosing?.nested.removeAll { $0 === self } }
        enclosing?.noteNestedProgress()
    }

    /// The executor of the scope this one was made in: a `withModelTesting` inside a
    /// `.modelTesting` test. What the inner scope does is progress of the test, which its
    /// own executor would otherwise not see: a test running many such scopes one after the
    /// other timed out as "did nothing" on a busy machine.
    private weak let enclosing: _DrainTestExecutor?
    private var nested: [_DrainTestExecutor] = []
    private var _nestedProgressNs: UInt64 = 0
    private func noteNestedProgress() { lock.withLock { _nestedProgressNs = _drainMonotonicNs() } }

    init(enclosing: _DrainTestExecutor? = nil) {
        self.enclosing = enclosing
        enclosing?.lock.withLock { enclosing?.nested.append(self) }
        enclosing?.noteNestedProgress()
    }

    /// The address of the test body's own task (0 until `_markTestBodyTask`).
    /// The body inherits `_TestExecutorBox.current` like any task it starts, but it is the
    /// one waiting in `settle`/`expect`, never work they wait for. So its own jobs are not
    /// routed: they run on the global executor, as they did before routing.
    private let _testBodyTask = Atomic<UInt>(0)
    func setTestBodyTask(_ address: UInt) { _testBodyTask.store(address, ordering: .relaxed) }

    /// Whether the calling code runs on the test body's own task.
    var isTestBodyTaskCurrent: Bool {
        let body = _testBodyTask.load(ordering: .relaxed)
        guard body != 0 else { return false }
        return withUnsafeCurrentTask { task in
            task.map { unsafeBitCast($0, to: UInt.self) == body } ?? false
        }
    }

    /// Whether `job` runs the test body's own task. A task's run job is the task object
    /// itself in the Swift runtime (`AsyncTask` derives from `Job`), so the job's address
    /// is the task's address.
    func isTestBodyJob(_ job: UnownedJob) -> Bool {
        let body = _testBodyTask.load(ordering: .relaxed)
        return body != 0 && unsafeBitCast(job, to: UInt.self) == body
    }

    // Process-wide executor activity across ALL per-test drain executors. Powers
    // `expect`'s GLOBAL-quiescence fail-gate: a still-unmet `expect` is failed
    // only when the WHOLE process is quiescent (no ready job in any test + no
    // global activity for the grace), not merely when this one test looks idle —
    // so a premature per-test fixpoint (e.g. a child parked mid-`clock.sleep`
    // while the run is busy) defers the fail until the work actually finishes.
    // Lock-free (relaxed atomics): this is bumped on every executor enqueue and
    // completion across all parallel tests, so it must not contend. The two
    // loads in `_globalSnapshot` need not be a consistent pair — the gate is a
    // heuristic guarded by a grace window, not a linearizable invariant.
    static let _globalOutstanding = Atomic<Int>(0)
    static let _globalLastActivityNs = Atomic<UInt64>(0)
    static func _globalSnapshot() -> (outstanding: Int, sinceActivityNs: UInt64) {
        let now = _drainMonotonicNs()
        let last = _globalLastActivityNs.load(ordering: .relaxed)
        // Floor `last` at (now − 1000 s) so a never-yet-active global counter
        // (last == 0) reads as a large-but-bounded idle span instead of the whole
        // monotonic uptime. NOTE: this expression CAPS `sinceActivityNs` at the
        // lookback constant, so the constant must stay far above every grace
        // window (`_expectGraceNs` is 2 s × scale) — a smaller "tidier" value
        // like 1 s silently closes the global fail-gate forever (fails then only
        // surface via the 120 s watchdog / test budgets; the deliberate-timeout
        // meta-tests go from ~2 s to end-of-run).
        return (_globalOutstanding.load(ordering: .relaxed), now &- max(last, now &- 1_000_000_000_000))
    }

    /// Monotonic-ns of the most recent `enqueue`. A task suspended mid-`await`
    /// (e.g. on a clock) re-enqueues when it resumes, bumping this — so the drive
    /// can require executor-idle to *persist* for a debounce window since the
    /// last enqueue, bridging the suspend→resume gap that an instantaneous idle
    /// check slips through (premature fixpoint).
    var lastEnqueueNs: UInt64 { lock.withLock { _lastEnqueueNs } }

    /// Per-test "is this test making progress?" signal for the trait-cap
    /// inactivity watchdog (`_parkUntilInactiveOrCancel`). Returns `now` while
    /// any job is running/ready (the test is actively working), otherwise the
    /// most recent enqueue/completion timestamp. The watchdog resets its window
    /// on every advance, so a healthy-but-slow test under full-parallel load —
    /// whose jobs queue behind hundreds on the shared drain queue but keep
    /// draining — never trips; only a test with NO executor activity for the
    /// full window (a genuine deadlock/runaway with a stalled executor) does.
    /// This is per-test isolated (each test owns its `_DrainTestExecutor`), so
    /// unlike a process-global signal it still catches a single hung test while
    /// the rest of the suite is busy.
    var activityNs: UInt64 {
        lock.withLock {
            outstanding > 0 ? _drainMonotonicNs() : max(_birthNs, max(_lastEnqueueNs, _lastCompletionNs))
        }
    }

    /// `activityNs` for the trait's inactivity watchdog, except that a job which has started
    /// only counts as activity while its thread uses the CPU. A deadlocked job never finishes,
    /// so to `activityNs` it is busy for good; here it goes quiet like any other stall.
    ///
    /// A job still queued counts as active: that is the machine being slow to give it a
    /// thread. (Not the held low-priority ones, which wait for this test's own jobs.)
    var watchdogActivityNs: UInt64 {
        let nested = lock.withLock { self.nested }
        return nested.reduce(ownWatchdogActivityNs) { max($0, $1.watchdogActivityNs) }
    }

    private var ownWatchdogActivityNs: UInt64 {
        lock.withLock {
            let now = _drainMonotonicNs()
            if outstanding > running.count + heldLowPriority.count { return now }
            var latest = max(_birthNs, max(_nestedProgressNs, max(_lastEnqueueNs, _lastCompletionNs)))
            for job in running.values { latest = max(latest, job.lastActiveNs(now: now)) }
            return latest
        }
    }

    /// Names the running jobs whose threads have used no CPU for `seconds`, or nil.
    func blockedJobsDescription(forAtLeast seconds: Double) -> String? {
        let limit = UInt64(seconds * 1_000_000_000)
        let blocked: [(site: FileAndLine?, ns: UInt64)] = lock.withLock {
            let now = _drainMonotonicNs()
            return running.values
                .map { (site: $0.site, ns: now &- $0.lastActiveNs(now: now)) }
                .filter { $0.ns >= limit }
                .sorted { $0.ns > $1.ns }
        }
        guard !blocked.isEmpty else { return nil }
        return blocked.map { job in
            let what = job.site.map { "A model task started at \($0._shortDescription)" } ?? "A task the test or its model started"
            return "\(what) is blocking its thread, and has used no CPU for \(_wholeSeconds(Double(job.ns) / 1_000_000_000)): a deadlock, or a call that waits for something that never comes."
        }.joined(separator: "\n")
    }

    func enqueue(_ job: consuming ExecutorJob) {
        enqueueCounted(UnownedJob(job), routed: false)
    }

    /// A job of a model task created at `site`, enqueued on that task's
    /// `_ModelTaskExecutor`. Runs exactly like `enqueue`, but on `runOn` (the task's
    /// preferred executor), and counts the resume for `site`.
    func enqueueModelTaskJob(_ job: UnownedJob, site: FileAndLine, runOn: UnownedTaskExecutor) {
        let now = _drainMonotonicNs()
        lock.withLock {
            var s = _taskResumes[site] ?? (count: 0, lastFireNs: 0)
            s.count += 1
            s.lastFireNs = now
            _taskResumes[site] = s
        }
        enqueueCounted(job, routed: false, runOn: runOn, site: site)
    }

    /// Snapshot of `_taskResumes`.
    var taskResumeStats: [FileAndLine: (count: Int, lastFireNs: UInt64)] {
        lock.withLock { _taskResumes }
    }

    /// A job routed here from the global executor by `GlobalJobRouting.swift`. Its task
    /// has no executor preference, so it must run as if on the global executor: run on
    /// this executor, the runtime would hop it straight back to the global one.
    func enqueueRouted(_ job: UnownedJob) {
        enqueueCounted(job, routed: true)
    }

    private func enqueueCounted(_ unowned: UnownedJob, routed: Bool, runOn: UnownedTaskExecutor? = nil, site: FileAndLine? = nil) {
        lock.withLock {
            if outstanding > 0 { enqueuesWhileBusy += 1 }
            outstanding += 1
            if !routed { ownOutstanding += 1 }
            _lastEnqueueNs = _drainMonotonicNs()
        }
        // Decided once per job, so a job enqueued before `retire()` and completed after
        // it still balances `_globalOutstanding`.
        let countsGlobally = !isRetired
        if countsGlobally {
            Self._globalOutstanding.wrappingAdd(1, ordering: .relaxed)
            Self._globalLastActivityNs.store(_drainMonotonicNs(), ordering: .relaxed)
        }
        let run: @Sendable () -> Void = {
            // While the job runs, this thread belongs to this test. The runtime enqueues an
            // executor hop with no current task, so `GlobalJobRouting` can't read the task-local
            // then; this thread-local still attributes it.
            let previous = _DrainTestExecutor.setRunningOnThisThread(self)
            let runningJob = _RunningTestJob(site: site)
            self.lock.withLock { self.running[ObjectIdentifier(runningJob)] = runningJob }
            if routed {
                _raiseLowPriorityTask(of: unowned)
                unowned.runSynchronously(on: globalConcurrentExecutor.asUnownedTaskExecutor())
            } else {
                unowned.runSynchronously(on: runOn ?? self.asUnownedTaskExecutor())
            }
            _ = _DrainTestExecutor.setRunningOnThisThread(previous)
            let (toFire, released): ([@Sendable () -> Void], [@Sendable () -> Void]) = self.lock.withLock {
                self.outstanding -= 1
                self.running[ObjectIdentifier(runningJob)] = nil
                self._lastCompletionNs = _drainMonotonicNs()
                var released: [@Sendable () -> Void] = []
                if !routed {
                    self.ownOutstanding -= 1
                    self.ownCompleted &+= 1
                    released = self.releaseHeldLowPriority()
                }
                guard self.outstanding == 0 else { return ([], released) }
                let fns = self.idleWaiters.map(\.fire)
                self.idleWaiters.removeAll()
                return (fns, released)
            }
            for dispatch in released { dispatch() }
            if countsGlobally {
                Self._globalOutstanding.wrappingSubtract(1, ordering: .relaxed)
                Self._globalLastActivityNs.store(_drainMonotonicNs(), ordering: .relaxed)
            }
            for f in toFire { f() }
        }
        if routed {
            // Routing counts a job; it must not change when the job runs. On the global
            // executor it runs at its own priority (the background-call pump is
            // `.userInitiated`), on a queue that is neither above the cooperative pool nor
            // starved by it (see `_routedDrainQueue`).
            let qos = _dispatchQoS(for: unowned.priority)
            let dispatch: @Sendable () -> Void = { _routedDrainQueue.async(qos: qos, flags: .enforceQoS, execute: run) }
            // A low-priority job waits for this test's own work first (see
            // `releaseHeldLowPriority`).
            let held = unowned.priority.rawValue < TaskPriority.medium.rawValue && lock.withLock {
                guard ownOutstanding > 0 else { return false }
                heldLowPriority.append((ownCompleted, dispatch))
                return true
            }
            if !held { dispatch() }
        } else {
            _sharedDrainQueue.async(execute: run)
        }
    }

    /// How many of this executor's own jobs may finish while a low-priority routed job is
    /// held before it runs anyway.
    static let lowPriorityHoldLimit: UInt64 = 512

    /// Releases held low-priority routed jobs once this executor's own work is idle, or once
    /// `lowPriorityHoldLimit` of its jobs have finished since a job was held. Call with
    /// `lock` held; run the returned closures after releasing it.
    ///
    /// A low-priority routed job is held because it runs *after* this test's own work on the
    /// global executor: the pool runs higher-priority work first. `Task.megaYield`, which
    /// `TestClock.advance` and `ImmediateClock` use between steps, relies on that. It yields
    /// through `.background` detached tasks so that a sleeper the clock just woke can run and
    /// sleep again before the clock looks for the next one. Run at default QoS (the floor in
    /// `_dispatchQoS`) those yields could finish first, and `advance` then skipped the
    /// timer's remaining ticks. Holding them until this test's work is idle makes the order
    /// deterministic instead of a matter of thread scheduling. The limit counts progress, not
    /// time: a busy loop of this test's own jobs can delay a held job, never starve it.
    private func releaseHeldLowPriority() -> [@Sendable () -> Void] {
        guard !heldLowPriority.isEmpty else { return [] }
        if ownOutstanding == 0 {
            defer { heldLowPriority.removeAll() }
            return heldLowPriority.map(\.dispatch)
        }
        var released: [@Sendable () -> Void] = []
        heldLowPriority.removeAll { entry in
            guard ownCompleted &- entry.heldAt >= Self.lowPriorityHoldLimit else { return false }
            released.append(entry.dispatch)
            return true
        }
        return released
    }

    /// The drain executor whose job is running on the current thread, if any.
    static var runningOnThisThread: _DrainTestExecutor? {
        guard let raw = pthread_getspecific(_runningExecutorKey) else { return nil }
        return Unmanaged<_DrainTestExecutor>.fromOpaque(raw).takeUnretainedValue()
    }

    /// Sets `runningOnThisThread`, returning the previous value. Unretained: only set
    /// for the duration of a job this executor itself runs.
    static func setRunningOnThisThread(_ exec: _DrainTestExecutor?) -> _DrainTestExecutor? {
        let previous = runningOnThisThread
        pthread_setspecific(_runningExecutorKey, exec.map { Unmanaged.passUnretained($0).toOpaque() })
        return previous
    }

    /// No executor job is ready/running this instant.
    var isExecutorIdle: Bool { lock.withLock { outstanding == 0 } }

    /// Suspend until `outstanding == 0` (event-driven — fired from `enqueue`'s
    /// completion, non-starvable, no QoS dependency), OR the GTS `deadlineNs`
    /// fires (the deadlock watchdog — `.userInitiated`, also non-starvable), OR
    /// the Task is cancelled. At-most-once resolution across all three.
    func waitUntilIdleOrDeadline(_ deadlineNs: UInt64) async {
        final class State: @unchecked Sendable {
            var cont: CheckedContinuation<Void, Never>?
            var timerCancel: (@Sendable () -> Void)?
            var resumed = false
        }
        let state = State()
        let id = lock.withLock { () -> UInt64 in nextWaiterId += 1; return nextWaiterId }

        let resolve: @Sendable () -> Void = { [self] in
            let cont: CheckedContinuation<Void, Never>? = lock.withLock {
                guard !state.resumed else { return nil }
                state.resumed = true
                state.timerCancel?()
                state.timerCancel = nil
                idleWaiters.removeAll { $0.id == id }
                let c = state.cont
                state.cont = nil
                return c
            }
            cont?.resume()
        }

        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let immediate: Bool = lock.withLock {
                    if Task.isCancelled || outstanding == 0 { state.resumed = true; return true }
                    state.cont = c
                    idleWaiters.append((id, { resolve() }))
                    return false
                }
                if immediate { c.resume(); return }
                let cancel = scheduleAfter(deadline: deadlineNs) { resolve() }
                let stale = lock.withLock { () -> Bool in
                    if state.resumed { return true }
                    state.timerCancel = cancel
                    return false
                }
                if stale { cancel() }
            }
        } onCancel: {
            resolve()
        }
    }
}
#endif

#if canImport(Dispatch)
/// The executor preference of one model task (`node.task`, `forEach`, ...) under
/// `.modelTesting`. It runs every job on the test's drain executor, exactly as the drain
/// executor itself would, and counts each one for the call site that created the task,
/// so the drive can name a task that resumes without end.
@available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
final class _ModelTaskExecutor: TaskExecutor, @unchecked Sendable {
    let base: _DrainTestExecutor
    let site: FileAndLine

    init(base: _DrainTestExecutor, site: FileAndLine) {
        self.base = base
        self.site = site
    }

    func enqueue(_ job: consuming ExecutorJob) {
        base.enqueueModelTaskJob(UnownedJob(job), site: site, runOn: asUnownedTaskExecutor())
    }
}
#endif

extension TestAccess {
    /// True when a per-test harness executor is installed (flag on, macOS 15+).
    var _isExecutorDriveActive: Bool {
        #if canImport(Dispatch)
        if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) {
            return _TestExecutorBox.current is _DrainTestExecutor
        }
        #endif
        return false
    }

    /// Drive the model to a STABLE fixpoint (quiescent across two consecutive
    /// checks). Outcomes:
    ///   • `.reached` — the fixpoint (however long it took; wall clock never
    ///     decides this).
    ///   • `.runaway` — evidence-based early fail: one reactive call-site
    ///     accumulated `_settleRunawayFireBound` fires since this wait began
    ///     and was still firing — unbounded same-site work, the runaway
    ///     signature, judged on work done rather than time elapsed so the
    ///     verdict is load-independent (a loaded machine reaches it later,
    ///     never falsely).
    ///   • `.gaveUp` — the Task was cancelled (trait cap / external kill;
    ///     the canceller owns the report) or the last-resort termination
    ///     ceiling (`_driveCeilingDeadlineNs`) elapsed.
    /// No executor → `.reached` (callers gate on `_isExecutorDriveActive`).
    func _driveToStableFixpoint(hangDeadlineNs: UInt64, graceNs: UInt64, runawayBound: Int? = nil) async -> _DriveFixpointOutcome {
        #if canImport(Dispatch)
        if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *),
           let exec = _TestExecutorBox.current as? _DrainTestExecutor {
            let bg = backgroundCall
            // The per-test main-registrar observation queue. Off-main model
            // writes deliver `withObservationTracking` / `Observed` / `onChange`
            // notifications by enqueueing the main registrar's willSet/didSet on
            // `context.mainCallQueue`, which drains on the shared `@MainActor`.
            // This is the queue earlier iterations EXCLUDED (Update 9) — but that
            // conflated it with the process-global `mainCall` global; the
            // observation-delivery queue is actually PER-CONTEXT (root context
            // owns it, children inherit), so the drive can safely wait on it: the
            // shared main thread always drains this test's items in finite time,
            // so the wait is bounded by the watchdog, never an inter-test hang.
            // Including it closes the observation-delivery gap that false-failed
            // onChange/Observed/event `expect`s under parallel load — the
            // satisfying consumer write was merely pending on this queue past the
            // grace (the dominant residual item-2 race). See
            // Docs/Contributing/TestDeterminismHistory.md (Update 12).
            let main = self.context.mainCallQueue
            // Quiescence = executor idle AND bg idle AND main-observation idle AND
            // no task pending its first run AND NO ACTIVITY OF ANY KIND for a
            // `graceNs` grace window. The grace debounces against the most recent
            // of (a) any `_noteActivity` — model write / event / probe /
            // task-body-start — and (b) any executor enqueue. So ANY activity (a
            // clock-parked task resuming and writing, an enqueue, an event,
            // an onChange consumer firing off the main drain) resets the window:
            // on a single test the system is quiet at once and the grace elapses
            // fast; under stress every resuming task keeps resetting it, so the
            // wait lasts as long as necessary and only declares quiescence once
            // the system is genuinely done. NON-STARVABLE throughout (counter +
            // GTS, never `.background`).
            // Runaway detection baseline: per-call-site reactive fire counts at
            // wait entry. A wait that never reaches its fixpoint because ONE
            // registration keeps firing accumulates an unbounded delta against
            // this snapshot; bounded pending work — however slowly load lets it
            // drain — cannot. The busy-side waits below are bounded to a short
            // re-check cadence (not the ceiling) so a runaway that never lets
            // the executor go idle is still inspected periodically.
            let fireBaseline = runawayBound != nil ? _reactiveFireStats() : [:]
            // Same baseline for model-task resumes: a `node.task` loop that never waits
            // for anything (a timer loop on a clock whose sleep returns at once) keeps
            // the executor busy without ever firing a reactive site.
            let resumeBaseline = runawayBound != nil ? exec.taskResumeStats : [:]
            while !Task.isCancelled {
                let now = _drainMonotonicNs()
                if now >= hangDeadlineNs { return .gaveUp }
                if let runawayBound, let runaway = _runawayFireDelta(since: fireBaseline, bound: runawayBound) {
                    return .runaway(site: runaway.site, fires: runaway.fires)
                }
                if let runawayBound, let runaway = Self._runawayDelta(of: exec.taskResumeStats, since: resumeBaseline, bound: runawayBound) {
                    return .runawayTask(site: runaway.site, resumes: runaway.count)
                }
                let checkDeadline = min(hangDeadlineNs, now &+ Self._runawayCheckIntervalNs)
                await exec.waitUntilIdleOrDeadline(checkDeadline)
                if !bg.isIdle { await bg.waitForCurrentItems(deadline: checkDeadline) }
                if !main.isIdle { await main.waitForCurrentItems(deadline: checkDeadline) }
                let queuesIdle = exec.isExecutorIdle && bg.isIdle && main.isIdle
                let idleNow = queuesIdle && !self.hasPendingStartWork
                if queuesIdle && !idleNow {
                    // Only a task pending its first run holds the window open, and none
                    // of the waits above suspended: they all resolve at once on idle
                    // queues, and a continuation resumed inside its own body does not
                    // suspend the task. Re-checking straight away would spin on this
                    // thread — and a pending task whose first job needs it (one spawned
                    // without the harness executor runs on the cooperative pool, which
                    // enough spinning waits fill up) could never start, while the
                    // pool-hosted trait-cap watchdogs starve too. Give the thread up for
                    // a poll interval instead; a task start is not an event the drive
                    // can await (the start may not even see this test's `ModelAccess`).
                    await _gtsSleep(Self._pendingStartPollNs, hangDeadlineNs: hangDeadlineNs)
                    continue
                }
                if idleNow {
                    // Debounce against COMPLETIONS too, not just writes and
                    // enqueues (`exec.activityNs` when idle = max(birth,
                    // lastEnqueue, lastCompletion)). A task suspended at
                    // `Task.yield` ends its job (executor idle) and re-enqueues
                    // only after a scheduler hop; measuring the grace from the
                    // last ENQUEUE — stamped before that job even ran, so
                    // pre-aged by the job's queue-wait plus run time under load
                    // — let the window be already-expired at the completion
                    // instant, and settle declared a fixpoint inside the
                    // completion→re-enqueue gap with the child mid-chain
                    // (`settleIsLoadIndependentAcrossChildTasks` on saturated
                    // CI runners, plain-parallel and TSan alike). A completion
                    // IS evidence the model just did work; requiring the grace
                    // of silence AFTER it closes the gap without widening the
                    // window — the corroborate-with-completed-work fix the
                    // grace-scaling revert called for.
                    let lastActivity = max(self._lastActivityNsLocked, exec.activityNs)
                    let sinceActivity = _drainMonotonicNs() &- lastActivity
                    if sinceActivity >= graceNs {
                        // Idle, and no activity of any kind for a full grace window. Main-actor
                        // jobs aren't counted, though, and a busy main thread can hold one back
                        // for longer than any grace.
                        if await self._mainQueueStaysSilent(exec, since: lastActivity) { return .reached }
                        continue
                    }
                    // Idle but recent activity — wait out the remainder of the
                    // grace (non-starvable), then re-check; a resuming task will
                    // have produced fresh activity and reset it by then.
                    await _gtsSleep(graceNs &- sinceActivity, hangDeadlineNs: hangDeadlineNs)
                }
            }
            return .gaveUp
        }
        #endif
        return .reached
    }

    #if canImport(Dispatch)
    /// Whether the main queue holds no work of this test: false as soon as going through it
    /// brings any activity, or on cancellation.
    ///
    /// The main queue runs in order, so once a job enqueued now has run, everything that was
    /// waiting there has run too. A main-actor task may go round again without doing anything
    /// the harness sees (a `Task.yield()`), hence several rounds. With a free main thread they
    /// take microseconds each.
    @available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *)
    private func _mainQueueStaysSilent(_ exec: _DrainTestExecutor, since lastActivity: UInt64) async -> Bool {
        for _ in 0..<20 {
            await Self._passThroughMainQueue()
            if Task.isCancelled { return false }
            guard exec.isExecutorIdle, backgroundCall.isIdle, context.mainCallQueue.isIdle, !hasPendingStartWork,
                  max(_lastActivityNsLocked, exec.activityNs) == lastActivity else { return false }
        }
        return true
    }
    #endif

    /// Returns when a main-actor job enqueued now has run, or when cancelled: a main thread
    /// that is stuck for good must not keep a wait alive past the test's time limit.
    static func _passThroughMainQueue() async {
        let waiting = LockIsolated<(done: Bool, continuation: CheckedContinuation<Void, Never>?)>((false, nil))
        let finish: @Sendable () -> Void = {
            waiting.withValue { state in
                defer { state = (true, nil) }
                return state.continuation
            }?.resume()
        }
        Task.detached { @MainActor in finish() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let done = waiting.withValue { state in
                    if !state.done { state.continuation = continuation }
                    return state.done
                }
                if done { continuation.resume() }
            }
        } onCancel: { finish() }
    }

    /// How often `_driveToStableFixpoint` re-checks while the only thing keeping the model
    /// from idle is a task that has not started yet. Cadence only — never a verdict.
    static var _pendingStartPollNs: UInt64 { 1_000_000 }   // 1 ms

    /// How often the busy-side waits in `_driveToStableFixpoint` wake to
    /// re-inspect the runaway-fire delta (and the termination ceiling) while
    /// the model stays continuously busy. Cadence only — never a verdict.
    static var _runawayCheckIntervalNs: UInt64 { 1_000_000_000 }   // 1 s

    /// The call-site with the largest reactive-fire delta since `baseline`,
    /// if any site both crossed `bound` and was still firing within the last
    /// second (a site that stopped firing lets the model reach its fixpoint
    /// on its own — only a still-hot site is runaway evidence).
    func _runawayFireDelta(
        since baseline: [FileAndLine: (count: Int, lastFireNs: UInt64)],
        bound: Int
    ) -> (site: FileAndLine, fires: Int)? {
        Self._runawayDelta(of: _reactiveFireStats(), since: baseline, bound: bound).map { ($0.site, $0.count) }
    }

    /// The call-site in `stats` with the largest count delta since `baseline`, if any
    /// site both crossed `bound` and was last counted within the last second. Shared by
    /// the reactive-fire and the model-task-resume runaway checks.
    static func _runawayDelta(
        of stats: [FileAndLine: (count: Int, lastFireNs: UInt64)],
        since baseline: [FileAndLine: (count: Int, lastFireNs: UInt64)],
        bound: Int
    ) -> (site: FileAndLine, count: Int)? {
        let now = _drainMonotonicNs()
        let stillFiringWindowNs: UInt64 = 1_000_000_000
        var best: (site: FileAndLine, count: Int)?
        for (fl, s) in stats {
            let delta = s.count - (baseline[fl]?.count ?? 0)
            guard delta >= bound,
                  s.lastFireNs != 0, now >= s.lastFireNs,
                  now &- s.lastFireNs <= stillFiringWindowNs else { continue }
            if best == nil || delta > best!.count { best = (fl, delta) }
        }
        return best
    }

    /// Grace window for `settle`'s fixpoint debounce. `settle` is forgiving (a
    /// slightly early settle just means the next line re-settles), so it uses a
    /// short grace. Tunable knob.
    ///
    /// **Deliberately NOT scaled by `SWIFT_MODEL_TIMEOUT_SCALE`** (unlike
    /// `_expectGraceNs`). 1.0.13 scaled it as "measurement calibration" for the
    /// TSan environment (uniform slowdown made few-ms scheduling hops read as
    /// 30 ms of quiet → rare premature fixpoints), and the field immediately
    /// falsified it: at a consumer's scale 5, the quiet bar became 150 ms, and
    /// a model in a legitimate tight retry loop — whose activity gaps clear
    /// 30 ms but not 150 ms under a full parallel plan — could never settle
    /// again, deterministically hanging two of that consumer's tests into their
    /// 120 s allowance (three consecutive CI runs,
    /// the last on a fully quiet machine). The general law it taught: the grace
    /// is not a tolerance to widen but a CONVERGENCE THRESHOLD — every
    /// millisecond added excludes another class of legitimately-busy model from
    /// ever settling, and scaling it couples settle's convergence to machine
    /// congestion, the exact disease the drive exists to avoid. The rare TSan
    /// premature-fixpoint tail is accepted (and documented) instead; if it ever
    /// needs closing, the fix must be evidence-based (e.g. corroborating a
    /// quiet window with completed-work accounting), never a wider window.
    static var _settleGraceNs: UInt64 { 30_000_000 }   // 30 ms, all scales

    /// Runaway-fire bound: how many deliveries a SINGLE reactive call-site may
    /// accumulate within one drive wait before the wait fails as a runaway.
    /// This is the drive's failure discriminator for "never reaches a
    /// fixpoint" — a unit of WORK, not time, so the verdict is
    /// load-independent: a saturated machine reaches the bound later, but a
    /// healthy wait (whose pending work is bounded, however slowly it drains)
    /// never reaches it at all. Sized orders of magnitude above any legitimate
    /// same-site burst observed in practice (tests deliver tens to hundreds of
    /// fires per site per wait; a feedback loop crosses this in seconds while
    /// unloaded). Meta-tests lower it via
    /// `TestAccessOverrides.$settleRunawayFireBound`.
    static var _settleRunawayFireBound: Int {
        TestAccessOverrides.settleRunawayFireBound ?? 50_000
    }

    /// **`expect` inactivity-fail window (option A — see Update 12/13).** `expect`
    /// NEVER self-fails at a mere fixpoint sample: a predicate that becomes true
    /// resolves *reactively and instantly* via `_noteActivity` (`.passed`), never
    /// via the drive. The drive's fixpoint only governs the FAIL path, and Update
    /// 8's theorem says no finite single-sample grace can distinguish "quiescent,
    /// never true" from "quiescent, a delayed resume is about to land." So instead
    /// of failing at the first 250 ms-quiet sample (which false-failed
    /// event/onChange/transition `expect`s whose satisfying work landed just after
    /// — the dominant residual), `expect` fails only after a *sustained* window of
    /// genuine inactivity: every `_noteActivity` / executor enqueue / queue drain
    /// resets it (the drive loops), so under contention the fail simply DEFERS
    /// until the model is truly quiet — no false fail. The window only bounds how
    /// fast a genuinely-wrong assertion surfaces when a human runs one test
    /// (the model goes quiet at once → fail in ~one window). 2 s default keeps
    /// that interactive fail reasonably fast while being robust to realistic
    /// resume delays; scaled by `timeoutScale` so CI gets proportionally more
    /// slack. (For a model that never goes quiet at all, the runaway-fire bound
    /// is the discriminator and `_driveCeilingDeadlineNs` the termination
    /// backstop.)
    static var _expectGraceNs: UInt64 {
        TestAccessOverrides.expectGraceNanoseconds ?? UInt64(2_000_000_000 * ModelTestingTraitOptions.timeoutScale)
    }

    /// How long THIS test must show no activity of its own (executor, model writes and
    /// events, observation queues) before `expect` fails an unmet predicate even though
    /// other tests in the process are still busy. Evidence-based like the grace: any
    /// activity of this test restarts it, so a slow-but-progressing test never trips it.
    /// Five grace windows give a load-delayed resume ample room (10 s at scale 1).
    static var _expectOwnQuietBoundNs: UInt64 {
        TestAccessOverrides.expectOwnQuietBoundNanoseconds ?? _expectGraceNs &* 5
    }

    /// Non-starvable sleep for `ns` (or until `hangDeadlineNs`), via GTS — used
    /// by the drive's debounce. Cancellation-aware.
    func _gtsSleep(_ ns: UInt64, hangDeadlineNs: UInt64) async {
        #if canImport(Dispatch)
        let target = min(_drainMonotonicNs() &+ ns, hangDeadlineNs)
        let s = _GTSSleepState(); let lk = NSLock()
        let fire: @Sendable () -> Void = {
            let c: CheckedContinuation<Void, Never>? = lk.withLock {
                guard !s.done else { return nil }
                s.done = true; s.cancel?(); s.cancel = nil
                let c = s.cont; s.cont = nil; return c
            }
            c?.resume()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let immediate = lk.withLock { () -> Bool in
                    if Task.isCancelled || s.done { return true }
                    s.cont = c; return false
                }
                if immediate { c.resume(); return }
                let cancel = scheduleAfter(deadline: target) { fire() }
                let stale = lk.withLock { () -> Bool in if s.done { return true }; s.cancel = cancel; return false }
                if stale { cancel() }
            }
        } onCancel: { fire() }
        #endif
    }

    /// `expect`'s driver: on each stable fixpoint, resolve the reactive predicate
    /// (`_noteActivity` → pass if now true) and then fail any still-unmet
    /// predicate (`_resolveUnmetPredicatesAtFixpoint` → `.timeout`). Loops to
    /// cover the registration race (the driver starts before `awaitPredicate`
    /// registers) and to re-confirm; `expect` cancels it once the wait resolves.
    func _startExecutorDrive() -> Task<Void, Never>? {
        #if canImport(Dispatch)
        if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *),
           _TestExecutorBox.current is _DrainTestExecutor {
            let hang = _driveCeilingDeadlineNs()
            let grace = Self._expectGraceNs
            let ownQuietBound = Self._expectOwnQuietBoundNs
            let exec = _TestExecutorBox.current as? _DrainTestExecutor
            return Task { [weak self] in
                guard let self else { return }
                let quiet = _ServedStopwatch()
                while !Task.isCancelled {
                    let outcome = await self._driveToStableFixpoint(hangDeadlineNs: hang, graceNs: grace, runawayBound: Self._settleRunawayFireBound)
                    // CRITICAL: bail the instant this driver is cancelled, BEFORE
                    // touching the shared `_pendingExpects`. `expect()` cancels its
                    // driver the moment its own `awaitPredicate` resolves; the very
                    // next sequential `expect` then registers a fresh predicate into
                    // the SAME per-test `_pendingExpects`. If this just-cancelled
                    // driver were to run `_resolveUnmetPredicatesAtFixpoint` on its
                    // way out, it would spuriously fail that next predicate as
                    // `.timeout` before its satisfying write/event arrived — a
                    // fast, window-independent false failure (the dominant
                    // executor-drive residual: lost last element of an accumulated
                    // Observed/onChange sequence). `_driveToStableFixpoint` returns
                    // non-`.reached` on BOTH cancellation and the ceiling, so gate on
                    // `Task.isCancelled` specifically.
                    if Task.isCancelled { break }
                    // A runaway in THIS test is decisive on its own: the model
                    // will never quiesce, so waiting for the global lull below
                    // would defer the fail forever (the runaway IS what keeps
                    // the process busy). Fail the pending predicates now —
                    // evidence-based, not wall-clock — and stop driving.
                    if case .runaway = outcome {
                        self._resolveUnmetPredicatesAtFixpoint()
                        break
                    }
                    // Same for a model task that loops without end; name it at its own
                    // call site, since the unmet `expect` alone would not point there.
                    if case let .runawayTask(site, resumes) = outcome {
                        self._noteRunawayTask(site: site, resumes: resumes)
                        self._resolveUnmetPredicatesAtFixpoint()
                        break
                    }
                    let reached = outcome == .reached
                    self._reevaluatePendingPredicates()       // resolve now-true predicates as .passed
                    // GLOBAL-quiescence gate on the FAIL (not per-test): only commit
                    // a fail when the WHOLE process is quiescent — no ready job in ANY
                    // parallel test's executor, and no global activity for `grace`.
                    // Rationale (trace-confirmed): the premature-fixpoint false-fails
                    // fire while THIS test looks idle (a child parked mid-`clock.sleep`
                    // is not a ready job) but the global system is still BUSY and the
                    // child is about to resume + write. Deferring the fail until a
                    // genuine global lull lets that work finish → the predicate passes
                    // reactively → no false fail. Under continuous parallel load the
                    // fail defers until the run winds down (slow-but-correct, the
                    // intended behaviour); serially/interactively the global system is
                    // quiet at once, so a genuinely-broken expect still fails promptly.
                    // settle() is unaffected — it uses `_driveToStableFixpoint`
                    // directly (per-test quiescence), not this driver.
                    let g = _DrainTestExecutorGlobalSnapshot()
                    let globalQuiescent = g.outstanding == 0 && g.sinceActivityNs >= grace
                    // The deferral is bounded by THIS test's own evidence. It exists for
                    // a child of this test whose resume is delayed by load elsewhere, and
                    // such a resume lands as this test's own activity, which restarts the
                    // bound. A test whose own executor, model and observation queues have
                    // all been still for `ownQuietBound` (five graces, far beyond a
                    // load-delayed resume) fails its unmet predicate however busy the
                    // rest of the process is. Without
                    // this bound, a busy neighbour (or a whole parallel run) kept the
                    // gate shut and the expect waited silently until the run ended or an
                    // outer kill (an xcodebuild per-test allowance) fired first.
                    let ownLastActivity = max(self._progressNs, exec?.activityNs ?? 0)
                    // In served time (`ServedTime.swift`): a machine that has yet to give this
                    // test its turns has not shown that the test is quiet.
                    let ownQuietNs = quiet.quietNs(lastActivity: ownLastActivity)
                    if !reached || (globalQuiescent && ownQuietNs >= grace) || ownQuietNs >= ownQuietBound {
                        self._resolveUnmetPredicatesAtFixpoint()  // fail still-unmet predicates
                        if !reached { break }                     // ceiling tripped (deadlock)
                        await Task.yield()
                    } else {
                        // Per-test quiescent but the global system is busy — defer the
                        // fail and re-check soon (cheap poll; non-starvable GTS sleep).
                        if !reached { break }
                        await self._gtsSleep(min(grace, 50_000_000), hangDeadlineNs: hang)
                    }
                }
            }
        }
        #endif
        return nil
    }

    /// Resolve every pending `.predicate` (`expect`) wait as `.timeout` — the
    /// model is quiescent with the predicate still unmet, so it will not become
    /// true. Settle/quiet-window entries are left to their own resolution.
    func _resolveUnmetPredicatesAtFixpoint() {
        var wakes: [CheckedContinuation<PredicateOutcome, Never>] = []
        lock {
            // Re-check cancellation INSIDE the lock. `expect()` cancels its
            // driver before returning, and the test's *next* `expect` registers
            // its predicate into `_pendingExpects` under this same lock — so if
            // a fresh predicate is visible here, the cancel that preceded its
            // registration is visible too (lock acquire orders both). The loop
            // head's `Task.isCancelled` gate alone leaves a window where a stale
            // driver, already past that check (e.g. its own `_noteActivity`
            // resolved the current expect, which triggered the cancel), would
            // fail the next predicate as `.timeout`.
            guard !Task.isCancelled else { return }
            for i in (0..<_pendingExpects.count).reversed() {
                let pending = _pendingExpects[i]
                if case .predicate = pending.mode {
                    pending.cancelAllHandles()
                    wakes.append(pending.continuation)
                    _pendingExpects.remove(at: i)
                }
            }
        }
        for cont in wakes { cont.resume(returning: .timeout) }
    }

    /// Implementation of the erased `ModelAccess` hook (the `override` itself
    /// must live in the class body — Swift forbids overriding in an extension).
    func _driveToStableFixpointErasedImpl() async -> Bool {
        guard _isExecutorDriveActive else { return true }
        return await _driveToStableFixpoint(hangDeadlineNs: _driveCeilingDeadlineNs(), graceNs: Self._expectGraceNs) == .reached
    }
}
