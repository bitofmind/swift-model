[← Back to README](../README.md)

## Testing

Because SwiftModel owns and tracks all of a model's state, events, and async tasks, tests are **exhaustive by default**: any side effect you don't explicitly assert fails the test. This catches the regressions ordinary unit tests miss — a loading flag that flickered, an error that appeared and cleared, a task left running.

### Setup

Add the `.modelTesting` trait, then anchor and drive the model as usual. Override dependencies in the `withAnchor` closure:

```swift
import Testing
import SwiftModel

@Test(.modelTesting) func testAddCounter() async {
    let model = AppModel().withAnchor {
        $0.factClient.fetch = { "\($0) is a good number." }
    }

    model.addButtonTapped()

    await expect(model.counters.count == 1)
}
```

Assertions `await` because state and event propagation are asynchronous.

Model tests run on macOS 15, iOS 18, tvOS 18 and watchOS 11 or later, and on Linux. A test target may have an older deployment target, but on an older simulator each model test fails with a message saying so.

#### Link `IssueReportingTestSupport` into every test target

Every test target that tests models should link the `IssueReportingTestSupport` product. Tests pass without it but run much slower, especially in parallel:

```swift
.testTarget(
    name: "MyFeatureTests",
    dependencies: [
        "MyFeature",
        .product(name: "IssueReportingTestSupport", package: "swift-issue-reporting"),
    ]
)
```

On toolchains before Swift 6.4 the product comes from the `xctest-dynamic-overlay` package instead. Linking `DependenciesTestSupport` from swift-dependencies works too, since it links `IssueReportingTestSupport`. In an Xcode project, add the same product to the test target's frameworks. SwiftModel can't link it for you, because it would then ship inside your app.

Why it matters: the first time a model resolves a dependency, swift-dependencies asks which test is running (`TestContext.current`). swift-issue-reporting answers that through a symbol in `IssueReportingTestSupport`. Without the library linked, the lookup fails, isn't cached, and repeats a full dynamic-linker search on every call. A large model tree resolves many dependencies, so in one 1,236-test suite this lookup was about a quarter of all CPU time and pushed tests past the 30 s cap. Linking the product cut the suite's CPU time by about 27%, and the timeouts went away.

### One anchored root per scope

A test scope tracks exactly one anchored model: `expect { }` wakes on that model's activity, and exhaustivity is checked against its tree. A second `withAnchor()` in the same scope is reported as an issue — it cannot be connected, and the model it returns is torn down immediately.

If the test needs a second model:

- **Make it a child** of the anchored root. One tree per scope is the supported shape, and `expect { }` then covers both models — this is usually the right answer even when the two models look like peers in production.
- **Keep it live but untracked** with `returningAnchor()`, holding the returned anchor yourself. This is the fit for peers that must run at the same time — two backends wired to each other, say — where the test drives one through the other and asserts only through the anchored root. `expect { }` will not wake on the untracked model's activity; that is the whole trade.
- **Give it a scope of its own** with a nested `await withModelTesting { … }`. Scopes nest sequentially, so this fits phases that follow one another — snapshot from one root, restore into a fresh one — rather than roots that must be live together. The inner model is torn down when the closure returns, and `expect { }` inside it sees only that model.

### Asserting state, callbacks, and events

`expect { }` accepts any number of `Bool` predicates and waits for them all to become true; `==` gives a pretty-printed diff on failure. Use `require` to wait for an optional child to appear before interacting with it:

```swift
await expect {
    model.count == 42
    model.isLoading == false
}

let row = try await require(model.counters.first)
row.counter.incrementTapped()
```

Pass a `TestProbe` wherever the model expects a callback closure — invocations are tracked automatically and asserted with `wasCalled`. Events sent via `node.send` are asserted with `didSend` inside an `expect` block:

```swift
let onFact = TestProbe()
let model = CounterModel(count: 2, onFact: onFact.call).withAnchor { … }
model.factButtonTapped()

await expect {
    onFact.wasCalled(with: 2, "2 is a good number.")
    model.didSend(.startMeeting)
}
```

#### `expect` or `#expect`?

Use `await expect { }` (or `try await require(_:)`) for model state that changes
asynchronously: anything set by a task, a clock, a stream, an observer or a child's
activation. It waits for the value, so the test can't race the model, and it counts the
read for exhaustivity. Swift Testing's `#expect` reads once, immediately:

- `#expect` is right for return values, locals, pure functions and state outside the
  model: mocks, recorders, `LockIsolated` values, files.
- `#expect` on model state is fine only when the line before set it synchronously
  (`model.increment(); #expect(model.count == 1)`). The read is still invisible to
  exhaustivity, so at `.full` that change is reported as unasserted.
- Never wait with `settle()` and then `#expect` on model state. Write the check as the
  `expect` predicate instead; `settle()` is not a flush for a following read.

```swift
model.refresh()
await settle()                             // ✗ flush, then read
#expect(model.items.count == 3)

model.refresh()
await expect { model.items.count == 3 }    // ✓ waits for it, and counts the read
```

### Exhaustivity

By default the trait enforces exhaustivity across these categories — anything unasserted fails the test at the end:

| Category | Must be consumed by |
|---|---|
| `.state` | an `expect` predicate reading the property (a `private`/`fileprivate` property is excluded — tests can't read it) |
| `.events` | `didSend(_:)` |
| `.tasks` | completing or being cancelled before the test ends |
| `.probes` | `wasCalled` |
| `.local` / `.environment` / `.preference` | an `expect` predicate |
| `.transitions` *(opt-in)* | sequential `expect` blocks matching recorded writes in order |

State failures show the full change chain from the baseline — including round trips that returned to the original value, which is how fire-and-forget mutations get caught:

```
Modifications not asserted:

    SearchModel.error: nil → NetworkError.timeout → nil
```

Scope a test to fewer categories with an absolute set or a relative modifier, at the suite, test, or block level:

```swift
@Test(.modelTesting(exhaustivity: [.state, .events]))   // only these
@Suite(.modelTesting(exhaustivity: .removing(.events)))               // composes with enclosing suite

await withExhaustivity(.off) { model.triggerSideEffects() }  // for part of a body
```

Scopes nest, and a scope that states no opinion inherits the enclosing one — the default
is `.inherited`, so a bare `withModelTesting { }` or `@Test(.modelTesting)` inside a
`@Suite(.modelTesting(exhaustivity: .off))` runs at `.off` too. Absolute presets
(`.full`, `.off`, `.state`, …) *override* what they inherit; relative modifiers
(`.adding`, `.removing`) compose with it. With no enclosing scope the base is `.full`.

#### Unit tests and integration tests

Exhaustivity checks everything the anchored model tree did, not just the model a test is
about. How useful that is depends on what the test anchors.

**A test of one model, or a small feature, is where exhaustivity pays off.** The action is
small, its effects are part of what the model promises, and "nothing else changed" is
worth asserting. It catches a property written as a side effect, a stray event, a
fire-and-forget write that returned to its original value, and an observer that keeps
firing. Keep these tests at `.full`.

**A test that anchors a large root is an integration test.** An app, document or session
model composes many children, and its children start observers in `onActivate()`. One
action then ripples into dozens of properties across the tree, most of them owned by
other models and incidental to what the test checks. At `.full`, such a test has to
assert the implementation details of every model it touches. It breaks when any of them
changes, and in practice the failure gets "fixed" by copying the reported values into the
test, which defeats the point of the check. For these suites, turn exhaustivity off and
assert what the test is about:

```swift
@Suite(.modelTesting(exhaustivity: .off))
struct EditorIntegrationTests {
    @Test func dropsClipOnTimeline() async {
        let editor = EditorModel().withAnchor()
        editor.drop(clip, at: .seconds(4))
        await expect { editor.timeline.clips.map(\.start) == [.seconds(4)] }
    }

    // Opt a test back in where the whole effect matters.
    @Test(.modelTesting(exhaustivity: .full)) func undoRestoresEverything() async { ... }
}
```

`expect` still waits for the predicate and still fails if it never holds; only the check
for unasserted changes is gone. To see what such a suite no longer checks, add
`diagnostics: .skippedAssertions` (see [Seeing what exhaustivity skips](#seeing-what-exhaustivity-skips)). Prefer `await expect` over a plain `#expect` for tracked
values even at `.off`, because a `#expect` doesn't wait for the model's async work.

Between the two, narrow exhaustivity to what an integration test can reasonably own: drop
events (`.removing(.events)`) or check `.state` only, exclude bookkeeping with
`@ModelExcluded` (below), use `settle()` after setting up the test so the setup writes are
not reported, and wrap noisy steps in `withExhaustivity(.off) { }`.

The Composable Architecture landed on the same split for its `TestStore`: exhaustive by
default, with non-exhaustive stores recommended for testing the integration of many
features. To see where a suite stands before choosing, run it with the audit (see
[Measuring what exhaustive testing would report](#measuring-what-exhaustive-testing-would-report)).

#### Excluding bookkeeping properties

Some properties are bookkeeping: a scenario log, a ledger, a generation counter, a clock's
`time`, a cache. A test can't or shouldn't predict them, so every action that touches one
fails exhaustivity, and the usual answer, turning exhaustivity off for the suite, loses all
of its value. Mark the property once on the model instead, and every test is protected:

```swift
@Model struct Player {
    var position = 0
    @ModelExcluded var scenarioLog: [String] = []        // every system
    @ModelExcluded(.exhaustivity) var generation = 0     // tests only
}
```

The property is tracked as usual: observation, `onChange` and `memoize` are unchanged, and
`expect { model.scenarioLog.count == 2 }` still works. The only difference is that an
unasserted write to it is never reported by an exhaustion check (after `expect`, at the end
of the test, under any exhaustivity), the same as for a `private` property. Under
`.transitions` its writes aren't required to be asserted either. The audit below still logs
them, with `"excluded": "attribute"`.

**What a bare `@ModelExcluded` means.** It excludes the property from *every* system that
understands exclusions: exhaustivity, undo (`trackUndo()` does not record it) and
`observeModifications()` (it does not fire), **including systems added in later releases**.
That is what you want for a log or a counter. To opt out of only some, name them:
`@ModelExcluded(.exhaustivity)`, `@ModelExcluded(.undo, .modifications)`. The flags are
copied verbatim into the generated `visit`, so the compiler checks them against
`ModelExclusion`.

Use it for values the test can't or shouldn't predict, and that no user-visible behaviour
depends on: logs, counters, timestamps, caches.

Don't use it to silence a real consequence of an action. If the property is something the
action is *meant* to change (an `isLoading` flag, an error, a selection), the test should
assert it; excluding it would hide exactly the regressions exhaustivity exists to catch. If
only one test doesn't care, exclude it from that test instead (below).

It applies to stored `var` properties of a `@Model`. It is a compile error on a computed or
`let` property, outside a `@Model`, or combined with `@ModelRef` or `@ModelDependency`, and
a warning on a `private` property when it only names `.exhaustivity` (already exempt). It has
no effect on a model- or container-typed property: their children are always tracked.

**Storage keys** take the same flags, at the declaration of the key:

```swift
extension EnvironmentKeys {
    var widthPerTime: EnvironmentStorage<Double> { .init(defaultValue: 1, excluded: .exhaustivity) }
}
extension LocalKeys {
    var renderCount: LocalStorage<Int> { .init(defaultValue: 0, excluded: .exhaustivity) }
}
extension PreferenceKeys {
    var total: PreferenceStorage<Int> { .init(defaultValue: 0, excluded: .exhaustivity) { $0 += $1 } }
}
```

Exhaustivity and `observeModifications()` honour a key's `excluded:`. Undo does not track
storage, so `.undo` is a no-op there. `excluded:` is not part of the key's identity.

If an environment key only mirrors a model property (an observer copies `widthPerTime` into
`node.environment.widthPerTime`), make it a `ComputedEnvironment` provided with `@Provides`
instead of excluding it (see [Hierarchy](Hierarchy.md#sharing-values-across-the-tree)). There is
then no copy to report: the test asserts the property, and descendants read it directly.

##### Excluding from a test

A test can make the same decision from the outside, for a property the model has no business
excluding. `excluding:` and `including:` take key paths, at three levels:

```swift
@Suite(.modelTesting(excluding: \EditorModel.lastOriginSample, \EnvironmentKeys.widthPerTime))
struct EditorTests {
    @Test(.modelTesting(including: \Player.scenarioLog))   // this test does assert the log
    func logsEachMove() async { ... }

    @Test func scrubbing() async {
        let model = EditorModel().withAnchor()
        await withExhaustivity(excluding: \EditorModel.playhead) {   // only inside the block
            model.scrub(to: 3)
            await expect(model.position == 3)
        }
    }
}
```

An inline `withModelTesting` scope takes them too, as arrays:
`withModelTesting(excluding: [\EditorModel.playhead]) { ... }`.

`\SomeModel.property` names that property on every instance of that model type;
`\EnvironmentKeys.x`, `\LocalKeys.x` and `\PreferenceKeys.x` name that storage key on every
model. Key paths of different models can be mixed in one list. These overrides only affect
exhaustivity; undo and `observeModifications()` are not a test's business.

The innermost scope that names a property wins: a block over the test over the suite.
A `withModelTesting` scope counts as a block, and inherits the lists of the scopes around it.
`including:` overrides an outer `excluding:` as well as `@ModelExcluded` and a key's
`excluded:`; within one scope, `including:` beats `excluding:`. Nested traits stack the same
way exhaustivity does, so a test trait adds to its suite's lists instead of replacing them.

A project can define its standing exclusions once, as a trait:

```swift
extension Trait where Self == ModelTestingTrait {
    static var appDefaults: Self {
        .modelTesting(excluding: \EditorModel.lastOriginSample, \EnvironmentKeys.widthPerTime)
    }
}

@Suite(.appDefaults) struct EditorTests { ... }
```

The key paths must be visible from the test, so excluding an `internal` property needs
`@testable import`, and a `private` property can't be named (it is already exempt).

#### Seeing what exhaustivity skips

Turn on diagnostics to see what a test's settings hide without making the test stricter.
`.racyReads`, on by default, fails the test: a test it reports passes or fails by timing. The
others never do. Each of their reports is recorded as a warning: Xcode and `swift test` show it on its own, apart
from failures and known issues, and the test still passes. Under XCTest, which has no
warnings, it is recorded as a known issue (an expected failure) instead.

```swift
@Suite(.modelTesting(exhaustivity: .off, diagnostics: .skippedAssertions))
struct EditorIntegrationTests { ... }

@Test(.modelTesting(diagnostics: .settleDiscards)) func refresh() async { ... }
```

| Diagnostic | Default | Reports |
|---|---|---|
| `.skippedAssertions` | off | what the categories the exhaustivity leaves out would have reported: with `.off`, every unasserted change, event and probe call |
| `.settleDiscards` | off | what each `settle()` discards when it resets the baseline, at the `settle()` call, whatever the exhaustivity |
| `.racyReads` | **on** | as a failure: a read the test made outside `expect` while the model still had work running, which that work then changed |
| `.readsAfterSettle` | off | a read the test made outside `expect` right after a `settle()` in the test body |
| `.exhaustivityAudit` | off | nothing as issues: it logs what `.full` exhaustivity would report (see [Measuring what exhaustive testing would report](#measuring-what-exhaustive-testing-would-report)) |
| `.all` | | all of them except `.exhaustivityAudit` |

Use them when deciding how strict a suite can be, or when a `settle()` might be hiding a
change a test should assert. Properties excluded with `@ModelExcluded`, a storage key's
`excluded:` or a test-side `excluding:` are not reported. `withModelTesting(diagnostics:)`
takes them too.

A scope changes the diagnostics of the scope it is nested in, starting from the defaults:
naming one adds it, `.removing(_:)` takes one away, and `.off` turns them all off.

```swift
@Test(.modelTesting(diagnostics: .removing(.racyReads))) func pollsWhileWriting() async { ... }
@Test(.modelTesting(diagnostics: [.settleDiscards, .readsAfterSettle])) func refresh() async { ... }
```

`SWIFT_MODEL_DIAGNOSTICS` changes the defaults for every test in the process, as a
comma-separated list applied in order: a name adds one (`settleDiscards`, `all`), `-name`
removes one (`-racyReads`) and `none` removes them all. `SWIFT_MODEL_DIAGNOSTICS_LOG=<path>`
also appends every finding to a file as a JSON line.

#### Reads that race the model

A plain `#expect(model.value == 1)` reads the value once, right then. If the model still has
work running that changes `value` afterwards, the test passes or fails by timing.
`.racyReads` (on by default) fails the test for such a read: it watches reads the test makes
outside an `expect`, `require` or `settle` predicate (or a `waitUntil` or `waitFor`) while
model work is in flight, and reports the ones whose property that work then writes before the
test's next assertion.

```swift
model.tapped()
#expect(model.lastOutcome != .returnedToSplit)   // reported: tapped()'s task writes lastOutcome later
await settle { model.lastOutcome != .returnedToSplit }   // waits for the model, then checks
```

A read counts as the test's whatever path it takes: a stored property, a computed property,
a model method returning a value. Reads the model makes are not the test's: those of an
action such as `tapped()` deciding what to do (a method that returns nothing, or a call that
also writes the model, starts a task or sends an event), and those of model code that runs on the test's task (`onActivate` during `withAnchor()`, an awaited model
method).

`.readsAfterSettle` (off by default) reports a read right after a `settle()` in the test
body. The model is quiet then, so the value is stable; the check is about style: the
assertion belongs in `expect`, which also counts the read for exhaustivity. A `settle()` in
a helper the test calls (a setup function settling past activation) doesn't count.

Both need the per-test executor and symbol lookup: macOS 15 and the matching releases of the
other Apple platforms. Elsewhere nothing is reported. A test that reads while the model works
on purpose (a stress test polling a value) turns the check off with
`.modelTesting(diagnostics: .removing(.racyReads))`. `SWIFT_MODEL_DIAGNOSTICS=-racyReads`
turns it off for a whole test run.

#### Measuring what exhaustive testing would report

To see how much a test suite would report at full exhaustivity (for example before turning
it on), run it with `SWIFT_MODEL_DIAGNOSTICS=exhaustivityAudit`, or turn the audit on for one
suite or test with `.modelTesting(diagnostics: .exhaustivityAudit)`. Nothing changes: every
test passes or fails as before, and nothing is recorded as an issue. Wherever an exhaustion check runs (after a passing `expect`, at the end of
the test) and wherever `settle` resets without checking, the audit works out what `.full`
minus `.tasks` would report, whatever the test is configured with, and logs it to standard
error. Set `SWIFT_MODEL_DIAGNOSTICS_LOG=<path>` to append one JSON line per finding to a
file instead, so the runs of several test processes can be collected in one place; the
diagnostics that report issues write their lines to the same file. The variables from 1.8,
`SWIFT_MODEL_EXHAUSTIVITY=audit` and `SWIFT_MODEL_EXHAUSTIVITY_LOG=<path>` (which turns the
audit on and gives it its own log), still work. A finding has the fields `test`, `suite`, `category` (`state`,
`event`, `probe`, `local`, `environment` or `preference`), `model`, `property`, `path`,
`depth` (from the anchored root), `dependency`, `site` (`after_expect`, `end_of_test` or
`settle_discard`), `configured` (the test's own exhaustivity reports it too, so it is a
real failure already), `epoch`, `origin`, `activated`, `equal` (the final value equals the baseline), `excluded` (what kept the write out of exhaustivity, so no test reports it:
`attribute` for `@ModelExcluded`, `storage` for a key's `excluded:`, `test` for a test-side
`excluding:`; `null` for a reportable write), `scope`, `lineage` and `change`.

`epoch` says when the write happened: `activation` (synchronously in `withAnchor` /
`onActivate`, or by a task started there until the first `expect` or `settle` has finished),
`pre_assert` (after activation, before the first `expect` or `settle`), `test` (after that)
or `teardown` (the harness tearing the models down at the end).

`origin` says which activation caused the write, whatever the epoch: `root_activation` (the
activation that anchoring the test's root set off, including the models it activated and
anything started from it), `added_activation` (a model the test added later, such as a child
appended to a collection, with its `onActivate()` and the tasks and observers started there),
or `null` when the test made the write itself. `activated` names the model whose
`onActivate()` was running. A task started in activation keeps its origin for as long as it
runs, so a clock or heartbeat observer started in `onActivate()` shows up as
`root_activation` in the `test` epoch.

`scope` says where the write sits relative to the models the test had asserted on when the
check ran, meaning the models whose data properties an `expect`, `require` or `settle`
predicate read (reading a child model or a collection of models only to reach into it
doesn't count): `asserted` (on one of them), `below_asserted` (on a descendant of one),
`outside`, or `none_asserted` before the test has asserted on any model. `lineage` lists
opaque ids of the written model and its ancestors, the model first. At the end of each test
the audit also writes one `"kind": "asserted"` line with the ids of every model the test
asserted on, so a summary can scope by the whole test as well.

```bash
SWIFT_MODEL_DIAGNOSTICS=exhaustivityAudit SWIFT_MODEL_DIAGNOSTICS_LOG=/tmp/audit.jsonl scripts/test
scripts/exhaustivity-audit-summary /tmp/audit.jsonl
```

The summary prints the tests with findings, their distribution, the shares by category,
site, epoch, origin and depth, the split of each origin and epoch into findings a `settle()`
dropped and findings that reach a check, the models activated mid-test whose activation
causes the most findings, the equal-value share, the most frequent properties, and how many
findings remain if each suite's top 1, 3, 5 or 10 properties are ignored. Findings with an
`excluded` mechanism are left out of all of these; the summary reports their count
separately, by mechanism, so the effect of the exclusions stays measurable. For logs with
`scope`, it also shows how many tests would still fail if the check covered only the
models the test asserted on, or their subtrees, both as asserted so far and over the
whole test.

### Settling

A model that does async work during activation — loading in `onActivate()`, subscribing to streams — may not be ready when `withAnchor()` returns, and asserting every intermediate activation change is brittle. `settle()` waits for activation to quiesce, then resets the exhaustivity baseline so your test covers only what happens *after*:

```swift
@Test(.modelTesting) func testRefresh() async {
    let model = DashboardModel().withAnchor()
    await settle()   // let activation finish; clear the baseline

    model.refresh()
    await expect { model.lastSyncDate != nil }
}
```

Pass a predicate (`settle { model.isReady }`) to also wait on a condition, or `resetting:` to keep some categories visible — e.g. `settle(resetting: .full.removing(.events))` lets events sent during activation still be asserted afterward.

A predicate is also how to check that something did *not* happen. `await expect { !model.timedOut }`
passes at once on the unchanged initial value, so it proves nothing. Advance the clock, then
wait for the model to go quiet with the predicate holding:

```swift
await clock.advance(by: .seconds(1))
await settle { !model.timedOut }   // quiet, and still not timed out
```

`settle()` and `expect` wait for all work the test starts: model tasks, and also a plain `Task {}` started from the test or from model code. That includes the tasks that third-party async operators start internally, such as AsyncAlgorithms' `combineLatest`, `merge` and `zip`. They can't see work woken from outside the test: a real-time `Task.sleep`, a GCD or delegate callback, or a network reply. Inject controlled dependencies for those.

### Time control

Inject a `ModelTestClock` to test timers without real delays. Time stands still until the test advances it:

```swift
let clock = ModelTestClock()
let model = TimerModel().withAnchor { $0.continuousClock = clock }

await clock.advance(by: .seconds(3))   // ticks at 1, 2 and 3 seconds
await expect(model.secondsElapsed == 3)
```

`advance` wakes one sleep at a time, each at its own deadline, and lets the model finish what that starts before it wakes the next. It also waits for the model before it starts and before it returns, so you don't need `settle()` around it. Unlike `settle()`, it doesn't clear changes the test hasn't asserted.

If your app has its own clock type, conform its test clock to `SteppableTestClock` to get the same `advance(by:)` and `advance(to:)`. The protocol has four members: the time now, the next deadline, waking one sleeper, and whether a given task is asleep. It doesn't refine Swift's `Clock`, so a clock built on `Date` can conform too:

```swift
extension MyTestClock: SteppableTestClock {                         // it already has `var now: Date`
    var nextDeadline: Date? { … }                                   // earliest deadline of all sleeps
    func wakeNext(through limit: Date) -> TestClockSleeper? { … }   // move the time there, wake that one
    func isSleeping(_ sleeper: TestClockSleeper) -> Bool { … }
}
```

`advance(by:)` takes a `TimeInterval` when the clock's time is a `Date`, and the time's own `Duration` when it is an `InstantProtocol`. With any other time type, use `advance(to:)`. If your clock already has an `advance(by:)` of its own, that one is still called: remove it to get this one.

Read `TestClockSleeper.current` inside the clock's sleep, and store it with the sleep. If the clock's module shouldn't import SwiftModel, store `withUnsafeCurrentTask { $0?.hashValue }` instead, and make the sleeper with `TestClockSleeper(taskHash:)` in the conformance, which can live in a test-support module.

The clocks in [swift-clocks](https://github.com/pointfreeco/swift-clocks) work as well, with two things to know. Its `TestClock` only wakes sleeps that were already registered when you call `advance`, so call `settle()` before each `advance`. Its `ImmediateClock` "sleeps" by awaiting detached background tasks, which run outside the test's scheduler and can starve when tests run in parallel.

### Signals and teardown work

`await node.signal(…)` returns once every handler it reached has finished, so you can assert on the result right after it. Work started by `onTeardown` or a handler's final `.removed` call runs on the test's executor even though its model is gone. `settle()` waits for it, and if the test removed the model and the work is still running when the test ends, it's reported as an active task. A fade parked on a `ModelTestClock` steps forward as you advance the clock:

```swift
host.player = nil                             // starts the player's onTeardown fade
await clock.advance(by: .seconds(1))
await expect(events.wasCalled(with: "stopped"))
```

Models still alive when the test ends are removed by the test harness. Their final calls run *after* the exhaustivity check, so what they do is neither checked nor reported. The scope waits for them before returning and cancels whatever is still parked, such as a fade on a clock nobody advances. So a test can let a model go at the end of `withModelTesting` and then assert that its cleanup ran.

### Refactor-resilient tests

SwiftModel tests assert **final state**, not the sequence of actions or effects that produced it. There is no action enum to enumerate and no `send`/`receive` script to keep in sync — you call a method and assert the outcome:

```swift
// Rename factButtonTapped(), split it into two, move work to a helper —
// the test keeps passing as long as model.fact ends up correct.
model.factButtonTapped()
await expect { model.fact == "42 is a great number" }
```

So you can freely restructure model internals and existing tests keep passing as long as the observable outcome is unchanged. The exhaustivity guarantee is undiminished — any state change you didn't assert is still a failure — the test is simply decoupled from *how* the model got there.

When you *do* want step-by-step fidelity — asserting each transition in order — opt into `.adding(.transitions)` and use sequential `expect` blocks, each matched against the next recorded write:

```swift
@Test(.modelTesting(exhaustivity: .adding(.transitions))) func testFact() async {
    model.factButtonTapped()
    await expect { model.isLoading == true }     // loading starts
    await expect {
        model.isLoading == false                 // loading completes
        model.fact == "42 is a great number"
    }
}
```

> Architectures that test against an ordered action sequence (such as TCA's `send`/`receive`) make this trade-off everywhere on purpose: encoding each step gives precise control, at the cost of tests that must change when those steps are refactored. With SwiftModel it's opt-in, per test.

### Tests that hang

A `.modelTesting` test that does nothing for 30 seconds fails, and the failure says where it
was: the `expect`, `require`, `settle` or `waitUntil` it was waiting in, and any task that is
blocking its thread, as in a deadlock. Slow is not stuck: as long as the test's own work moves
along, or the machine hasn't got round to it yet, the 30 seconds start over.

If something else limits how long a test may run, such as xcodebuild's
`-maximum-test-execution-time-allowance`, tell SwiftModel, so that the test fails with that
explanation instead of being killed without one. Give the limit in seconds:

```
TEST_RUNNER_SWIFT_MODEL_TEST_ALLOWANCE=120 xcodebuild test … -maximum-test-execution-time-allowance 120
```

(xcodebuild passes variables on to the test process when they start with `TEST_RUNNER_`; with
`swift test`, set `SWIFT_MODEL_TEST_ALLOWANCE`.) The test then fails 10 seconds before the limit.

For the call stacks of a whole stuck process: the run that kills it from outside (xcodebuild's
per-test allowance, a CI step timeout) usually leaves no trace of where it was stuck. Set
`SWIFT_MODEL_STALL_SAMPLE_DIR=<directory>` to have the process sample itself first (macOS
only). A thread outside the Swift concurrency pool checks once a second, and when one of
these lasts `SWIFT_MODEL_STALL_SAMPLE_SECONDS` (default 90):

- a `.modelTesting` test is still running,
- a job sent to the Swift cooperative pool has not run,
- a block sent to the main queue has not run,

it runs `/usr/bin/sample` on the process and writes `swiftmodel-stall-<pid>-<n>.txt`: why it
looked stalled, the `.modelTesting` tests running and for how long, whether the pool and main
queue are answering, and the call stacks of every thread. A `[TRAIT timeout]` writes one too.
At most 3 are written per process. Pick a threshold below the allowance that kills the
process, with room for `sample` to run (a few seconds). `sample` pauses the process's threads
while it walks them, so a report slows every test running in that process; a stalled process
loses nothing by it. The watchdog only captures: it fails no test. Without the variable it does
not start.

### Xcodeproj Setup

> **App target prerequisite:** any Xcode app target using SwiftModel must add `OTHER_LDFLAGS = $(inherited) -weak_framework Testing` to its build settings for the app to launch, independently of whether you have tests. See [Install](../README.md#install).

If your test target uses `BUNDLE_LOADER` (the Xcode default when testing an app binary), add one more setting on the **app target**:

```
ENABLE_TESTING_SEARCH_PATHS = YES
```

This makes the testing APIs available inside the app binary, which the test bundle inherits via `BUNDLE_LOADER`. Do **not** also add `SwiftModel` to the test target's Frameworks — the bundle gets all symbols from the app, and the extra link causes duplicate-symbol errors.
