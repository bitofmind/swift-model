import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Routing global-executor jobs into the per-test drain executor
//
// A plain `Task {}` (or `Task.detached`, or a task-group child of one) has no
// task-executor preference, so its jobs go to the global concurrent executor,
// where the drive can't count them. Third-party async operators start such tasks
// internally — AsyncAlgorithms' combineLatest/merge/zip/debounce/... — so a
// write → operator task → model consumer chain has a hop `settle()` can't see.
//
// `Task {}` does inherit task-locals, though, including `_TestExecutorBox.current`.
// The runtime calls `swift_task_enqueueGlobal_hook` for every global enqueue, on
// the enqueuing thread. If the enqueuing task belongs to a `.modelTesting` test,
// the job is handed to that test's drain executor instead, so it is counted like
// any model job. Its task keeps no preference: when it next suspends, its resume
// goes through this hook again. The test body's own task is left alone: it is the
// one waiting in settle/expect, not work they wait for. Once the test has ended its executor is retired and
// routes nothing more: a task that outlives its test runs on the global executor again.

#if canImport(Dispatch) && (canImport(Darwin) || canImport(Glibc))
private typealias _EnqueueGlobalOriginal = @convention(thin) (UnownedJob) -> Void
private typealias _EnqueueGlobalHook = @convention(thin) (UnownedJob, _EnqueueGlobalOriginal) -> Void

private nonisolated(unsafe) let _enqueueGlobalHookSlot: UnsafeMutablePointer<_EnqueueGlobalHook?>? = {
    guard let sym = dlsym(dlopen(nil, RTLD_NOW), "swift_task_enqueueGlobal_hook") else { return nil }
    return sym.assumingMemoryBound(to: _EnqueueGlobalHook?.self)
}()

/// The hook installed before ours, if any (e.g. ConcurrencyExtras'
/// `withMainSerialExecutor`); jobs we don't route go to it.
///
/// A lazily initialised global `let`, not a `var` assigned at install: our hook reads
/// it on whatever thread enqueues, and the hook slot is published with a plain store,
/// so a `var` written just before that store had no happens-before edge to those
/// reads (TSan-reported). A global `let` is read through `swift_once`, which orders
/// every read after its one initialisation. `_installGlobalJobRouting` forces it
/// before installing our hook, so it captures the hook in place before ours.
private let _previousEnqueueGlobalHook: _EnqueueGlobalHook? = _enqueueGlobalHookSlot?.pointee

private let _installGlobalJobRouting: Bool = {
    if ProcessInfo.processInfo.environment["SWIFT_MODEL_ROUTE_GLOBAL_JOBS"] == "0" { return false }
    guard let slot = _enqueueGlobalHookSlot else { return false }
    // Capture the hook in place now, before ours replaces it.
    withExtendedLifetime(_previousEnqueueGlobalHook) {}
    slot.pointee = { job, original in
        if #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *),
           !_GlobalJobRouting.bypass,
           let exec = (_TestExecutorBox.current as? _DrainTestExecutor) ?? _DrainTestExecutor.runningOnThisThread,
           !exec.isRetired,
           !exec.isTestBodyJob(job) {
            exec.enqueueRouted(job)
            return
        }
        if let previous = _previousEnqueueGlobalHook {
            previous(job, original)
        } else {
            original(job)
        }
    }
    return true
}()


enum _GlobalJobRouting {
    /// Set in SwiftModel's own harness tasks, whose jobs the drive already tracks another
    /// way (the background-call drain task), so they are not routed.
    @TaskLocal static var taskBypass = false
    /// The hook runs on the enqueuing thread, so starting such a task sets a thread-local
    /// instead: a write can start it, and must bind no task-local (see `ModelAccess.active`).
    static var bypass: Bool { threadLocals.bypassesJobRouting || taskBypass }
}

/// Installs the hook once per process. Called when a test's drain executor is made.
func _ensureGlobalJobRouting() {
    _ = _installGlobalJobRouting
}
#else
enum _GlobalJobRouting {
    @TaskLocal static var taskBypass = false
}

func _ensureGlobalJobRouting() {}
#endif
