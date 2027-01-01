# Memoize: how it works and what can go wrong

Read this before changing `memoize` (`Sources/SwiftModel/Model+Changes.swift`), the
`update()` tracker and `AccessCollector` (`Sources/SwiftModel/Internal/ObservationTracking.swift`),
or `MemoizeCacheEntry` / `markMemoizeDirty` (`Sources/SwiftModel/Internal/AnyContext.swift`).

Memoize grew through many staleness fixes, and each fix closed one interleaving. The table
below lists every hazard we know of and the test that pins it, so a change can be checked
against all of them rather than only the one in front of you.

## The moving parts

- **Cache entry** (`MemoizeCacheEntry`): `value`, `notifiedValue`, and two counters.
  `dirtyVersion` counts dependency changes; `cleanVersion` is the `dirtyVersion` the stored
  value incorporates. An evaluation captures `dirtyVersion` *before* `produce()` and
  advances `cleanVersion` to that, so a write during `produce()` keeps the entry dirty.
- **Two ways to compute.** A *read* of a dirty entry recomputes inline, without
  re-tracking (under `isInsideMemoizeProduce`), and writes the result back silently. A
  dependency change schedules a coalesced *background re-evaluation* (`performUpdate` on
  the `BackgroundCallQueue`). This is the only place that re-registers dependencies and
  the only place that notifies observers. It stores its result through `commit`, which
  dedups against `notifiedValue`, not `value`, so a silent write-back can't swallow a
  notification. If a read has already stored a newer result, `commit` keeps that one and
  notifies about it. (With the test-only `.disableMemoizeCoalescing`, re-evaluations run
  synchronously and a dirty read also stores through `commit`, notifying.)
- **Readers that need every change.** `onChange`, `Observed` and `task(id:)` don't merge
  changes by default. While one of them reads a memoize, directly or through another memoize,
  a dependency change re-evaluates it at once on the writing thread instead of queueing
  (`hasReaderNeedingEveryChange`, asked at each change). Other readers, such as SwiftUI, never
  cause that. The writes of one transaction re-evaluate it once.
- **First evaluation** runs without the tree lock. `memoizeSetupsInProgress` counts writes
  that land before the entry exists, so the entry starts dirty.
- **Memoize reads memoize.** `memoizeDependents` records which memoizes read which, and
  `markMemoizeDirty` marks readers dirty on an inner memoize's clean-to-dirty transition.
  A reader on another context also records the edge in its own `memoizeReadEdges`, and its
  teardown removes the edge from the inner context.
- **Thread-locals**: `enclosingMemoize` (records the reader edge),
  `isInsideMemoizeProduce` (shields an inline recompute's reads from the outer observer),
  `isInsideAsyncPerformUpdate` (forces a background re-evaluation to run `produce()`),
  `skipsObservationRegistrar` (keeps tracked evaluations off Apple's registrar), and
  `forceObservation` (`touch()`).
- **Lock order**: the test write lock is taken before the tree lock on first access.

## Hazards and the tests that pin them

*Deterministic* means the test fails on every run without the fix. *Stress* means it
fails only when a race goes the wrong way, so a pass is weak evidence.

Numbers 18 and 19 were about `resetMemoization`, which 2.0 removed; code refers to the
hazards by number, so the rest keep theirs.

| # | Hazard | Test | Strength |
|---|---|---|---|
| 1 | One value-changing write leaves the entry dirty for good, so every read runs `produce()` | `MemoizeThrashTests.produceCountSettlesAfterDependencyWrite` | deterministic |
| 2 | While the background re-evaluation is starved, every read recomputes | `MemoizeThrashTests.starvedRevalidationDoesNotProducePerAccess` | deterministic |
| 3 | A write during a background `produce()` is marked clean with the older value | `MemoizeHazardTests.writeDuringABackgroundReevaluationKeepsTheEntryDirty` | deterministic |
| 4 | A reader marks the entry clean before its recompute is stored, so a second reader gets the old value | `MemoizeChainFreshnessTests.readDuringAnotherReadersRecomputeIsFresh` | deterministic |
| 5 | A dirty read cleans the entry, the background re-evaluation then serves the cache, reads nothing and drops every subscription | `MemoizeHazardTests.reevaluationAfterADirtyReadStillTracks` | deterministic |
| 6 | An equal-value recompute leaves the entry dirty or loses tracking | `MemoizeDirtyObservationTests.testMemoizeTrackingNotLostAfterIsSameTrue` (+ variants) | deterministic |
| 7 | A memoize reading a memoize is stale between a write and the inner background update | `MemoizeHazardTests.aMemoizeReadingAMemoizeIsFreshBeforeTheInnerReevaluation` (+ `MemoizeChainFreshnessTests` loops) | deterministic |
| 8 | An inner memoize first read during an outer inline recompute tracks nothing, for good | `MemoizeHazardTests.aMemoizeFirstReadDuringAnInlineRecomputeTracksItsInputs` (+ `MemoizeChainFreshnessTests.dependencyPickedUpLater`) | deterministic |
| 9 | A cycle of stale reader edges recurses forever | `MemoizeChainFreshnessTests.cycleOfStaleEdgesEnds` | deterministic |
| 10 | The first `produce()` holds the tree lock | `MemoizeFirstEvaluationLockTests.treeLockIsFreeDuringFirstProduce` | deterministic |
| 11 | A write during the first `produce()` is lost | `MemoizeFirstEvaluationLockTests.dependencyChangeDuringFirstProduceIsNotLost` | deterministic (same thread) |
| 12 | An inline recompute's reads leak to the outer observer | `MemoizeIsolationTests.produceReadsAreShieldedFromOuterAccess` | deterministic |
| 13 | A cold first read leaks the memoize's inputs to the reader's tracking | `MemoizeIsolationTests.coldReadDoesNotLeakInputsToOuterTracking`, `coldNestedMemoizeDoesNotLeakIntoOuterMemoize` | deterministic |
| 14 | The same, through the second `produce()` a `debug:` memoize runs on first read | `MemoizeHazardTests.debugColdReadDoesNotLeakInputsToOuterTracking` | deterministic |
| 15 | A re-evaluation racing a teardown runs `produce()` on the removed model | `MemoizeHazardTests.aReevaluationHeldAcrossATeardownDoesNotRunTheProducer` (DEBUG only; + `MemoizeDuringTeardownTests` loop) | deterministic |
| 16 | A model removed during its first evaluation keeps an entry and live tracking on the dead context | `MemoizeHazardTests.removalDuringTheFirstEvaluationLeavesNoEntry` | deterministic |
| 17 | A queued re-evaluation fires after the model is removed | `ConcurrencyTests.memoizeCallbackDoesNotFireAfterModelRemoved` | stress |
| 20 | Memoize on a removed or never-anchored model reports or caches | `RemovedModelReadTests.neverAnchoredModelComputesMemoizeSilently`, `removedChildReadsItsLiveAncestorsWithoutReporting` | deterministic |
| 21 | AB-BA deadlock: tree lock then test write lock on first access | `MemoizeLockOrderDeadlockTests.memoizeFirstAccessConcurrentWithWritesStaysSettled` | stress |
| 22 | Under a probe access, a nested memoize inverts the write-lock order | `MemoizeProbeLockInversionTests.memoizeUnderProbeAccessDoesNotInvertWriteLockOrder` | stress |
| 23 | A nested memoize's first access crashes | `MemoizeTests.testDeeplyNestedMemoizeFirstAccess` | deterministic |
| 24 | `touch()` on a dependency is swallowed by the equal-value check | `TouchTests.testTouchPropagatesThroughMemoize`, `touchPropagatesThroughMemoizeReadInTheTransaction` | deterministic |
| 25 | A model built inside `produce()` carries the collector out, so its writes bypass the tester | `MemoizedAncestorWriteTests.writeThroughMemoizedAncestorReachesTester` | deterministic |
| 26 | A first read inside `withUntrackedModelReads` tracks nothing | `MemoizeThrashTests.firstAccessInsideUntrackedScopeStillTracksDependencies`, `UntrackedReadsTests.memoizeSetUpInsideUntrackedScopeStillTracks` | deterministic |
| 27 | Reads inside (nested) transactions are stale | `MemoizeEdgeCaseTests.testNestedTransactions`, `MemoizeTests.testMemoizeRecomputationDuringTransactionDefer` | deterministic |
| 28 | An equal value notifies observers | `MemoizeTests.testEquatableMemoizeSuppressesObserverNotifications`, `MemoizeEdgeCaseTests.testIsSameWithDirtyPath` | deterministic |
| 29 | `debug:` prints the wrong trigger or previous value | `MemoizedAttributeTests.debugOptionsArePassedThrough`, snapshot `DebugTests` | deterministic |
| 30 | A removed reader on another model leaves its edge in `memoizeDependents` (a closure, and a dirty mark per change) | `MemoizeHazardTests.removedReadersLeaveNoEdgesOnTheMemoizeTheyRead` | deterministic |
| 31 | A re-evaluation overtakes the first evaluation; the first finds no entry yet and cancels the tracking, so the entry stored next is stale for good | `MemoizeHazardTests.reevaluationOvertakingTheFirstEvaluationKeepsTracking` (DEBUG only) | deterministic |
| 32 | An observer that doesn't merge changes misses changes to a memoized value it reads | `EveryChangeTests.aMemoizeDeliversEveryChange`, `aMemoizeReadingAMemoizeDeliversEveryChange` | deterministic |
| 33 | A memoize recomputes on the writing thread with no such observer, or once per write in a transaction | `EveryChangeTests.aMemoizeWithoutSuchAnObserverMerges`, `aMemoizeMergesAgainOnceTheObserverIsGone`, `aTransactionDeliversOneChange` | deterministic |
| 34 | A background re-evaluation stores its older result over the newer one a read stored, and the entry looks clean, so the next read goes back | `MemoizeHazardTests.anOlderReevaluationKeepsTheValueANewerReadStored` | deterministic |

## Today's recompute counts

`MemoizeHazardTests` also pins how often `produce()` runs, which is behaviour rather than a
bug. A change to *when* memoize recomputes (for example, a lazy memoize that waits for a
read when nothing has read it since its last notification) should change these tests on
purpose:

- `reevaluatesAfterEveryWriteWithoutAReader`: one background re-evaluation per write, read
  or not.
- `writesWhileTheReevaluationIsQueuedCoalesce`: writes made while one is queued share it.
- `aReadBeforeTheReevaluationComputesTwice`: a read that beats the queued re-evaluation
  computes, and the re-evaluation computes again.

## Should memoize wait for a read? (measured, December 2026)

A lazy memoize would skip a background re-evaluation when nothing has read the memoize
since its observers were last notified. We measured how much that would save with a
per-memoize counter (`SWIFT_MODEL_MEMOIZE_STATS`, added in 6e26770 and extended in
d2a7b6c, 4c04ada and 7a1e1f3, then removed unreleased; revert the removal to measure
again). In a large downstream app's editor scenarios, re-evaluations nobody was observing
cost about 2.4 s of 4.7 s of background work in the heaviest 160 s scenario. Three
expensive memoizes (40 to 120 ms per evaluation) accounted for almost all of it, and every
other scenario spent 120 ms or less. A lazy memoize would also move that cost onto the
thread that reads the value next, often the main thread. So memoize stays eager; the fix
for an expensive memoize is in the app.

## Known gaps

- Hazard 17 is pinned only by a stress test.
- Hazards 21 and 22 are lock-order inversions. `LockOrder` (see
  [TestInfrastructure.md](TestInfrastructure.md#lock-order)) now stops any test that takes
  the locks in the wrong order, on one thread. But since the first evaluation runs without
  the tree lock (hazard 10), removing the write lock that `memoize` takes on first access
  no longer causes an inversion in any test, so nothing pins that line.

## Writing a memoize test

Stage the race; don't loop over it. Give the suite `.backgroundCallIsolation` so the test
owns its background queue, and do the memoize's first read on the test task so the
memoize uses that queue. Then:

- block the queue with `backgroundCall { semaphore.wait(...) }` to hold re-evaluations back;
- hold one `produce()` with a gate (see `Gate` in `MemoizeHazardTests`, `ProduceGate` in
  `MemoizeChainFreshnessTests`) to stage a write or a reset during an evaluation;
- hold a background re-evaluation just before its teardown check with the DEBUG-only
  `_memoizeReevaluationWillCheckTeardown` hook (anchor with `.memoizeReevaluationHook`,
  and filter on your model's context);
- wait with `backgroundCall.waitUntilIdle(deadline:)` and `waitUntil`, never a sleep.

Check a new test by reverting the fix it guards: it must fail on every run.
