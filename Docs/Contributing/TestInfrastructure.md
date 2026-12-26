# Test infrastructure

Contributor notes on the testing framework internals: when to use `ModelTester` directly, the `GlobalTickScheduler`, timeouts and scaling, and the known load-sensitive tests. Read before touching `Sources/SwiftModel/Testing/`, the executor drive, or when investigating a flaky test.

## `ModelTester` directly — only for specific cases

Direct use of `ModelTester(model, ...)` (requires `@testable import SwiftModel`) is reserved for two scenarios:

1. **Post-deallocation verification**: Tests that need the model to actually be released to observe lifecycle behavior — teardown logs (`"d:tag"`), `onCancel` callbacks, stream termination. `@Suite(.modelTesting)` holds a strong reference for the full test duration, preventing deallocation. Use the `waitUntilRemoved` pattern with `withAnchor()`:

   ```swift
   // Do NOT put this in @Suite(.modelTesting) — it would hold the context alive.
   struct MyLifetimeTests {
       @Test func testTeardown() async {
           let testResult = TestResult()
           await waitUntilRemoved {
               MyModel().withAnchor {
                   $0.testResult = testResult
               }
           }
           // Assert post-deallocation behavior
           #expect(testResult.value.contains("d:tag"))
       }
   }
   ```

   Files currently in this category: `UniquelyReferencedTests`, `ModelDependencyTests`, `ModelDependencyBehaviourTests`, `ObserveAnyModificationLifetimeTests`.

2. **Testing the testing framework itself**: `OutputSnapshotTests` uses `withModelTesting` + `assertIssueSnapshot` to capture and snapshot the failure messages produced by the framework. The `didSendOnUnanchoredModel` test requires direct access to `TestAccess.TesterAssertContext` internals.

## Timeouts and `SWIFT_MODEL_TIMEOUT_SCALE`

A per-test 30 s wall-clock cap is enforced by the `.modelTesting` trait. Hangs surface as `[TRAIT timeout]` rather than freezing CI. Override the absolute value via the `SWIFT_MODEL_TEST_TIMEOUT` env var (seconds, float).

The cap is an inactivity window (`_DrainTestExecutor.watchdogActivityNs`). A queued job counts as activity, since the machine has yet to give it a thread. A running job counts only while its thread uses CPU, so a deadlock goes quiet and fails after one window. A job that spins is active, and only the ceiling (10 windows) ends it. The failure names the wait the test was in (`_TestWaitLog`) and the site of any blocked model task.

**`SWIFT_MODEL_TEST_ALLOWANCE`** — the per-test limit of whatever runs the tests, in seconds. The test is failed 10 s ahead of it (a fifth ahead of a limit under 50 s), never scaled. If the process is too stuck to record that, the message goes to standard error halfway through what is left.

**Served time (`ServedTime.swift`)** is what the limits count: the trait's window and ceiling, `expect`'s quiet time before it fails, and `waitUntil`. Probes go round the concurrency pool, the test executors' queue and the main thread, and time moves only when a round comes back, by at most 100 ms. On an overloaded machine "30 s" is therefore 300 rounds in which the test had its turn and did nothing. A main thread that is blocked (no CPU use) is left out, so a hang there can't stop the time that reports it. If the pool itself is stuck, served time stops; twice the ceiling in real time then ends the test.

**`SWIFT_MODEL_TIMEOUT_SCALE`** — the multiplier that served time replaces, still honoured for now. CI doesn't set it. Don't reach for it: a test that needs it on a slow machine has a limit in real time that should be served time, or an event.

## Lock order

A thread takes SwiftModel's locks in this order (`LockRank` in `LockOrder.swift`):

1. `AnyContext.lock`, one per model tree. `TestAccess.lock`, which guards the test harness's
   record of the model, is the same lock.
2. `Context.Reference.lock`, one per model.

It may re-enter a lock it already holds. The writers' `acquireWriteLock()` calls date from
when the test harness had a lock of its own; now they only re-enter the tree lock.

`SWIFT_MODEL_LOCK_ORDER=trap` checks this on every acquisition and stops at the first one
out of order. `scripts/test` and CI's macOS jobs set it (Apple platforms only: elsewhere
`NSRecursiveLock` can't be subclassed). `log` prints each distinct stack and carries
on: use it to survey a change. A wrong order is found on one thread, every run, without
the race that turns it into a deadlock, but only on code paths a test runs. When it's off,
the locks are plain `NSRecursiveLock`s.

Not checked: the order between two trees' locks (a model grafted into another tree keeps
its own lock), and the small leaf locks (`racyLock`, `parentsLock`, `LockedValue`, …).

## Global-job routing (`GlobalJobRouting.swift`)

A plain `Task {}` doesn't inherit a task-executor preference (SE-0417), so its jobs go to the global executor, which the drive can't count. Third-party operators start such tasks internally (AsyncAlgorithms' `combineLatest`, `merge`, `zip`, `debounce`, …; upstream apple/swift-async-algorithms#341), so a write → operator task → model consumer chain had a hop `settle()` couldn't see. On a loaded machine `settle()` returned before a `TestClock` sleep behind the operator was registered, and the following `advance` missed it.

A `Task {}` does inherit task-locals. The first drain executor installs `swift_task_enqueueGlobal_hook` (process-wide; the hook is runtime SPI, the same one ConcurrencyExtras' `withMainSerialExecutor` uses). For each global enqueue it attributes the job to a test and hands it to that test's `_DrainTestExecutor`, which counts it like its own jobs:

- **By task-local.** The hook runs on the enqueuing thread, so `_TestExecutorBox.current` is the enqueuing task's test. This covers `Task {}` creation and continuation resumes from test or model code. The `BackgroundCallQueue` drain task runs with its test's box set (`testExecutorBox`), because `Observed` delivers from there.
- **By thread.** The runtime enqueues an executor hop with no current task. While a drain job runs, a thread-local (`_DrainTestExecutor.runningOnThisThread`) names its executor, so a hop off our queue is still attributed.

A routed job runs with the global executor as its task executor, not ours: run on ours, the runtime sees a task with no preference on the wrong executor and hops it straight back to the global one. It is dispatched at its own priority (`_dispatchQoS(for:)`): below OS 27 the drain queue is default QoS, and the `.userInitiated` work routed onto it was starved behind CPU-bound test bodies (on macOS 15 CI a removed child's teardown missed a fixed 5 s wait). Its priority is floored at default, though: the test waits on every routed job, and a `.utility`/`.background` job kept its QoS under `.enforceQoS`. `.background` is the throttled darwinbg tier, which a saturated CI runner starved for minutes: a downstream app's test hung 180 s with its process idle and its only queued work on two background threads that never ran. The trait's inactivity watchdog counts a queued job as activity, so it never fired and the runner's per-test allowance killed the test with no report.

The floor took away an ordering that `Task.megaYield` depends on. `TestClock.advance` and `ImmediateClock` yield through `.background` detached tasks between steps, so that a sleeper the clock just woke can run and sleep again before the clock looks for the next one. Throttled at background QoS, those yields always lost to the model's work. At default QoS they could win, and `advance(by: .seconds(6))` then delivered two of a 1 s timer's six ticks (the Standups example's `RecordMeetingTests`, about 1 run in 700). So a routed job below `.medium` priority is now held until the test's own executor work is idle (`releaseHeldLowPriority`), or until 512 of its jobs have finished since, so a busy loop delays it but can't starve it. The order is then decided by the executor, not by thread scheduling. `TestClockAdvanceTickTests` gives the timer's tick several hops, which fails about 14 runs in 20 without the hold.

The floor also has to follow the task past its first `await`. A routed task that calls `Task.yield` is put back on the cooperative pool's queue for the task's own priority, and the enqueue hook runs only once that queue does, with no current task and on an unmarked thread, so the job can be neither routed nor counted. Awaiting a task raises its priority, so this showed only when a `megaYield` task yielded before the test body reached `.value`: its resume then sat on the background queue, which on a CI runner under TSan got no thread for up to 73 s, while served time (default priority) ran on and the trait failed the test for doing nothing. So a low-priority routed task is raised to default priority before it runs (`_raiseLowPriorityTask`). `GlobalJobRoutingTests.routedLowPriorityTaskStaysAtDefaultQoSAfterYield` forces that order.

The background-call drain task is not routed (`_GlobalJobRouting.bypass`). The drive already waits on that queue (`isIdle`), and counting its jobs as executor work put them in `_globalOutstanding`, which kept `expect`'s global-quiescence fail gate busy: tests that fail at the fixpoint waited until the end of the run (iOS 26 simulator: suite 55 s → 321 s; macOS 15 CI hit the job limit). Only the calls it delivers run with the test's box set, so the tasks they wake are still attributed. Jobs enqueued from outside any test (timer threads for real `Task.sleep`, GCD callbacks, the main actor) go to the global executor as before. `SWIFT_MODEL_ROUTE_GLOBAL_JOBS=0` turns the routing off, to compare. A hook installed earlier is chained: jobs we don't route go to it.

## Signal-handler runs (`onSignal`, `onTeardown`)

A handler's run is never hosted by its own model: the model may be removed mid-run, or already be gone for the final `.removed` call. Under `.modelTesting` runs are registered in `TestAccess.signalWork` (a `Cancellations` owned by the test, never sealed with the tree) and spawned on the executor captured when the handler was registered. So the drive and `settle()` see them (`hasPendingStartWork`), and `checkExhaustion(checkTasks:)` reports them. At scope exit, `beginHarnessTeardown()` makes `SignalHandler.onCancel` defer its removal call (`deferRemovalCall`). The deferred calls start after the exhaustion check and `onRemoval()`, get driven to quiescence, and then `cancelSignalWorkAndAwaitUnwind` cancels what's left and waits for it to unwind (bounded by the drive, not wall-clock).

## `GlobalTickScheduler` (GTS) — settle's deadline source

`Sources/SwiftModel/Internal/GlobalTickScheduler.swift` is the GCD-backed deadline scheduler that every wait primitive (`expect`, `settle`, `waitUntil`, the per-test trait cap) routes through. Key design points worth knowing before touching it:

- **One-shot timer source, not periodic.** The timer is armed for the soonest pending deadline; after each fire it re-arms to the next-soonest, or stops if no deadlines remain. Zero idle CPU; natural coalescing when many deadlines cluster within tens of ms.
- **Timer fires at `.userInitiated` QoS** so deadlines surface promptly regardless of cooperative-pool load.
- **Per-callback execution priority.** Each scheduled entry carries a `CallbackPriority`:
  - `.responsive` (default) — callback runs inline on the timer's `.userInitiated` GCD queue. Used for the 30 s trait cap, polling (`waitUntil`), and `expect`'s 5 s budget callback. `expect` is purely reactive, so a wall-clock fast-fail at the budget is the correct signal — if the predicate hasn't been re-evaluated by then, the test is genuinely stuck.
  - `.deferential` — callback hops to `DispatchQueue.global(qos: .background)` before executing. Used by **in-test** settle's quiet-window check. The failure signal should only fire once higher-priority cooperative-pool work has drained — otherwise we'd declare "stuck" based on wall-clock without consulting the scheduler signal we built the mechanism to listen for. Under parallel test execution, fast-fail on wall-clock provides no benefit (the test slot would have been busy with other tests' work regardless), so deferring to `.background` is strictly an improvement. Predicate evaluation itself stays inline on every `_noteActivity`, so the happy-path latency is unchanged.
- **Cleanup settle uses `.responsive`** — by the time `checkExhaustion` runs, `cancelAllRecursively` has torn down active tasks and the 200 ms cleanup window absorbs cancel-handler writes naturally. Deferring here would stall every test's teardown behind the `.background` queue's drain cadence, producing visible test-bunching clusters.
- **No load-aware scaling, no multipliers.** `GTS` doesn't track or apply a `load_factor`. Adaptation under load lives entirely in the OS scheduler's QoS prioritisation of `.background` work. This is deliberate — earlier iterations with scaling caused either feedback loops (2024 "congestion debt") or fragile one-spike-pins-a-deadline-for-seconds patterns.
- **Diagnostic tracing**: set `SWIFT_MODEL_GTS_TRACE=1` to write per-event logs to `/tmp/swift-model-gts-trace.log` and `/tmp/swift-model-settle-trace.log`. Tags every `schedule`, `armTimer`, `fire`, `_quietDeadline` call with absolute monotonic-ns timestamps for correlating settle latency with GTS scheduling.

## Known load-sensitive tests under extreme parallel stress

The full suite is **clean on both serial and parallel CI**, and clean on local sub-x100 parallel runs. A small set of tests can flake at extreme parallel stress on a developer machine (x1000+) — typically because the test asserts a timing property that depends on the cooperative pool's scheduling cadence, which we don't control. None block CI.

**Resolved (drive path):** the four clock-driven tests that previously headed this
list — `ClockTests.testImmediateClock`, `ChildActivationTaskTests.childTasksCompleteBeforeTeardown`,
`ClockTests.testClockStepByStep`, `OnChangeTests.testOnChangeCancelPreviousDiscardsStalework`
— are now stable on the drive via two distinct mechanisms, because they were two
distinct classes of problem:

- **Main-actor work can't be counted.** A main-actor job goes straight to the main queue
  and no hook reports it, so an idle executor plus a grace of silence also describes a
  model whose next step is stuck behind a busy main thread. Before
  `_driveToStableFixpoint` says `.reached` it therefore goes through the main queue
  (`_mainQueueStaysSilent`): the queue runs in order, so once a job enqueued now has run,
  so has everything that waited there. Twenty rounds without any activity are required,
  because a task may go round again (`Task.yield()`) without doing anything visible.
  Pinned by `SettleMainActorTests`.
- **Premature-fixpoint (work routed *through* the executor)** — `testImmediateClock`
  and `childTasksCompleteBeforeTeardown`. Their pending work (immediate-clock ticks,
  child activation tasks) runs on the drain executor, so it's countable. Fixed by the
  **global-quiescence fail-gate** in `TestExecutorDrive.swift`: a still-unmet `expect`
  is only failed once the *whole process* is executor-quiescent (`_globalOutstanding == 0`
  across all parallel tests + no global activity for the grace), not merely when the
  one test looks idle. A child parked mid-`clock.sleep` while the run is busy no longer
  trips a false fixpoint — the fail defers until the work actually completes and the
  predicate passes reactively. The global counter is a relaxed Swift 6 `Atomic` (lock-free
  hot path on every enqueue/completion).
- **TestClock registration ordering (work parked *off* the executor)** — `testClockStepByStep`
  and `testOnChangeCancelPreviousDiscardsStalework`. Their pending work is a `TestClock`
  deadline, invisible to *any* executor-quiescence accounting, gated by an
  `advance`-vs-`subscribe` race (the consumer must register its `clock.sleep` before the
  test advances). This is a TestClock scheduling property, not a model invariant, so it's
  fixed **test-side**: `await settle()` after `withAnchor` and between steps parks the
  timer (registering its next deadline) before each `advance`. This is the documented
  `settle()`-after-`withAnchor` pattern; the old code relied on `Task.yield()` ordering
  (the point-free `megaYield` gamble) to win the race, which parallel load loses.

The discriminator for any new clock/timing flake: **is the pending work routed through
our executor?** If yes, the drive/global-gate owns it (a real framework responsibility —
don't paper over it with a manual `settle()`). If it's parked on an external clock with a
registration race, the test owns the ordering (`settle()` before `advance`).

The remaining flake surface is tests where the assertion's success depends on a quantity of cooperative-pool work (ticks, sleeps, task starts) that under x1000 saturation can't all be scheduled within the wall-clock budget:

  • `MemoizeDirtyObservationTests.testDirtyPathWithOnModifyCallback` — `#expect(updateCount.value >= 1)` after a 5 s poll for a memoize-coalesced `performUpdate` to fire its `onModify` callback.
  • `MemoizeTests.testMemoizeWithNestedModelMutations` (`.accessCollector`) and `testMemoizeWithBranchingDependencies_WithAnchor` (`.observationRegistrar`) — both wait on `expect` that the memoize's recompute has settled to the expected final value after rapid-fire mutations. Under parallel-test load the coalesced `performUpdate` Task and the test's `expect` evaluator interleave in ways that can let the predicate see partial state; rate ~1–2/100 at x100 parallel.
  • `StandupsTests.testRecordTranscript` / `testSpeechRecognitionFailure_Continue` (Examples/Standups) — `await clock.advance(by: .seconds(6))` releases 6 timer wake-ups at once; under x1000 saturation the 6 tick-processing steps don't all get CPU slots before the next `expect`'s budget expires.
  • `DualRegistrarTests.testObservedStreamWithModelAccessingObservable` — Observable interop, not officially supported. Listed for completeness; expected to flake.
  • `UpdateStreamTests.testRaceVariant` (and `testRace`) — two unstructured `Task {}` (one writes `count = 7`, one starts a `forEach(Observed)` collector) racing the Observed registration gap; asserts convergence (`counts.last == 7`). A lost update in the gap (rare, ~per-1000) fails it. Pre-existing on both flag states; not specific to the executor-drive.

These are a small remnant of a much larger tail that the executor-drive removed: on the legacy wall-clock path (which now survives only as the automatic fallback for test hosts that can't run the drive — pre-macOS-15 / pre-iOS-18 / older Swift / WASM), the dev-machine `--parallel` flake population was ~5–10× larger. The drive is the unconditional default wherever it can run; there is no opt-out flag. See `Docs/Contributing/TestDeterminismHistory.md`.

When investigating new load flakes, check first whether the test matches this pattern (asserting a property whose truth requires N cooperative-pool slots to land within a fixed wall-clock budget, or relying on coalescing/observation timing that the cooperative scheduler doesn't guarantee) before chasing a library bug.

**Never hard-code a *shorter-than-default* `waitUntil(..., timeout:)` in a
drive-less suite.** `waitUntil` only becomes load-tolerant when the executor-drive
is installed — and the drive is installed by `ModelTestingTrait` **only**. A suite
written without `@Suite(.modelTesting)` falls back to the plain wall-clock budget
`timeout × SWIFT_MODEL_TIMEOUT_SCALE`. Two families of suite are drive-less:
the `waitUntilRemoved` / post-deallocation pattern (`ModelDependencyTests`,
`ModelDependencyOverrideTests`, `ReduceHierarchyTests`, …), and suites carrying
only `.backgroundCallIsolation` (`MemoizeDirtyObservationTests`) — that trait
swaps a `BackgroundCallQueue` task-local and installs no executor. An explicit timeout
*shorter* than the 5 s default is therefore a fixed budget with no scheduler signal
behind it, and scaling only stretches that smaller base: 3 s becomes 18 s on the TSan
job (scale 6) where the default would give 30 s, and TSan's 5–15× slowdown plus
parallel execution on a 2–3 core runner can exceed 18 s. That is exactly how `ModelDependencyOverrideTests.sharedInjectedDepActivatedOnce`
flaked on 2026-08-13 (run 31711303262, no TSan report — a bare timeout). Omit the
argument and inherit the 5 s default unless a test genuinely needs a *longer* one.
