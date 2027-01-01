# Changelog

All notable changes are documented here. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.0.0/).

---

## [Unreleased]

---

## [1.15.4] — Memoize keeps the newest value, and a transaction deadlock

### Fixed

- **A failed `expect(condition)` or `settle(condition)` is reported in the test.** Without a block, the failure pointed to a line inside SwiftModel's own `ModelTestingTrait.swift`. It now points to the call, or to the `line:` passed to it.
- **A memoized value could go back to an older one for a moment.** If a dependency changed twice in quick succession, a read could return the new value, and the next read the one before it, until the background re-evaluation caught up. The older result no longer replaces a newer one, and observers are told about the newer one.
- **Moving or removing a model inside a `node.transaction` could deadlock.** An observer with `coalesceUpdates: false`, or a `waitUntil`, that reads the model's environment or parents was evaluated inside the transaction, while it held the tree's lock. If another thread evaluated the same observer at that moment, the two waited for each other for good. The observer now updates when the transaction has ended, as it does for a property.

---

## [1.15.3] — Tests see writes and events through a model's first reference

### Fixed

- **A test sees writes through the reference a child was set up with.** After `let child = Child().withDependencies { … }` (or `withActivation`) and `parent.child = child`, a write through `child` reached the model but not the test, so `expect` failed with "the tester's recorded state never caught up". Only tests were affected: the app's views and observers got the write.
- **A test sees events sent through the reference a child had before it was added.** After `let child = Child()` and `parent.child = child`, `child.node.send(…)` reached the parent but not the test, so `didSend` failed. A test that is exhaustive on events may now report one it missed before.

---

## [1.15.2] — Models in several trees, a task-group crash on iOS 17, and optional dependencies

### Fixed

- **A default dependency model activates in every hierarchy under `.singleOwnership`.** When
  two anchored hierarchies used the same default dependency model (`liveValue` or
  `testValue`) at the same time, the second one's instance never got its `onActivate()`:
  no tasks or observations ran, though its state could be read and written.
- **Changing a dependency model in place stays in the tree being configured.** `withDependencies { $0.store.value = 5 }` wrote into the shared `static let` default (or into a live model of another tree, or an ancestor's override). In tests, the first such change became the default for every later test in the process, and once a test had used the model, later changes of this kind were ignored. The change now goes to a copy that overrides the dependency for that tree or child. If you set `$0.store = myStore` first, changes still go to `myStore`.
- A model used by several trees, such as a dependency's `static let testValue` or a store that
  two tests inject, has live children in each. In the second tree the models it held were still
  those of the first: writes to them were refused, or, with both trees alive at once, reached
  the other tree and could deadlock.
- A model held by such a model keeps the `withDependencies` it was made with in every tree, not
  only in the first.
- Two models that inject the same dependency model share it also when that model is in use in
  another tree at the time, such as in a test running at once.
- **A dependency with an optional type can be read.** `node.apiKey` and `@ModelDependency(\.apiKey) var apiKey: String?` always returned `nil`, whatever the dependency's default or override.
- **Storing a model inside itself no longer crashes.** A write that would make a model hold itself, directly or through other models (a parent stored in its own child, or two siblings stored in each other), overflowed the stack. It is now reported as an issue and leaves the property as it was. To point back at a parent, use `@ModelRef`.
- **On iOS 17, macOS 14 and older, using a model in the body of `withTaskGroup` could crash the app.** The Swift runtime there aborts when a task-local is bound in a group's body, and SwiftModel bound one when it evaluated a `memoize`, wrote a property, or ran `node.transaction` or a synchronous `node.ifAlive`. A SwiftUI view that was redrawn from inside the group crashed too. These no longer bind a task-local. Still not possible in a group's body on those systems: anchoring a model, adding a child model, `node.task` and similar, and the first read of a dependency. Do that work in a `Task` of its own or after the group.
- **A test that times out says how long it ran.** The failure named only the 30 s limit, so a test that worked for minutes and then went quiet looked as if it had failed after 30 s.
- **Undo copies live models under their tree's lock.** With undo tracking on, a child model's state was copied without it, so a write from another thread at that moment could crash the app or put a half-written value in the undo stack. Found by reading the code, not from a reported crash.

### Tests

- **The test harness and the model tree share one lock.** They had one each, and every write and read had to take the two in the same order or a test could deadlock. There is no order to get wrong now.

### Documentation

- **How to use one live model from two anchored roots.** Injecting the same model gives each root its own instance; a `@ModelRef`, or a dependency holding a `ModelRef`, points at the live one.

---

## [1.15.1] — Fix a TestClock.advance stall, a dependency-loop crash and rejected-write leftovers

### Fixed

- **A `.modelTesting` test could stand still in `TestClock.advance` on a busy Mac.** `advance` awaits a series of background-priority tasks. When one of them yielded before the test had started to await it, it was left on a queue that a busy machine can leave without a thread for over a minute, and the test failed with `[TRAIT timeout] … did nothing for 30.0 s`. Such tasks now run at default priority in a test.
- **Two dependency models that read each other no longer crash.** Reading each other linked them in a loop, and walking the tree then overflowed the stack: when the root went away, when a test ended, or with `observeModifications()`. Now the read that would close the loop works without a link.
- **A rejected write no longer breaks the new models in it.** Storing a removed model in a collection or container property is reported and the property keeps its value, but the new models in the same write were already registered as children. The next write then removed them, or stored them without running `onActivate()`. Now the whole value is checked before any of its models is registered, so they can be stored again.
- **A removed model no longer comes back to life inside a new one.** Storing a removed model is reported and rejected, but not when it was inside a new model, as in `items.append(Group(items: [removed]))`: it was accepted and became active again. That is now reported and rejected too. Store a new model instead, or point at the removed one with `@ModelRef`.

---

## [1.15.0] — waitUntil / waitFor, advance(by:) for every test clock, single-ownership leak fix

### Added

- **`advance(by:)` for every `SteppableTestClock`, not only `ModelTestClock`.** Your own test clock can now write `await clock.advance(by: 1)` instead of `await clock.advance(to: clock.now.addingTimeInterval(1))`. It takes a `TimeInterval` when the clock's time is a `Date`, and the time's `Duration` when it is an `InstantProtocol`. If your clock already has an `advance(by:)` of its own, that one is still called until you remove it.
- **`waitUntil { }` and `waitFor { }` wait for model state.** `try await waitUntil { isReady }` waits for a condition, and `let url = try await waitFor { documentURL }` waits for a value that isn't `nil` and returns it. Both work inside and outside models, see every change to stored properties, and throw `CancellationError` when the task is cancelled, so the code after them never runs by mistake.

### Changed

- **`SteppableTestClock` requires `now`.** A conforming clock that has no `now` property must add one.

### Fixed

- **With `.singleOwnership`, a dependency model injected at the root is removed with the root.** A model set with `withAnchor { $0.service = Service() }` or `returningAnchor { … }` was never removed when the anchor went away, so a long-running `node.task` or `node.forEach` of it was never cancelled, and it kept the model and all of the tree's dependencies in memory. Now it is removed and its tasks are cancelled with the root, as without the option.
- **The library compiles for static Linux (musl) again.** 1.14.0 failed there with `value of optional type 'pthread_t?' must be unwrapped`. CI now builds the library with the static Linux SDK too.

---

## [1.14.0] — A test clock that steps through every sleep, and test timeouts that say where

### Added

- **`ModelTestClock`, a test clock that waits for the model, and the `SteppableTestClock` protocol behind it.** `await clock.advance(by: .seconds(3))` moves the time one sleep at a time and lets the model finish what each wake-up starts before the next one. A one-second timer ticks three times, with no `settle()` before or after. Main-actor tasks are waited for too. Unlike `settle()`, it doesn't clear changes the test hasn't asserted. If you have your own clock type, conform it to `SteppableTestClock` (three members) and it gets the same `advance(to:)`.
- **`TestClockSleeper(taskHash:)`, so a clock can conform to `SteppableTestClock` without its module importing SwiftModel.** The clock stores `withUnsafeCurrentTask { $0?.hashValue }` with each sleep, and the conformance, in a test-support module, makes the sleeper from it.
- **`SWIFT_MODEL_TEST_ALLOWANCE`, for tests with a time limit from outside.** xcodebuild can end a test that runs too long, and then nothing says where it was stuck. Set this to the same number of seconds and SwiftModel fails the test 10 seconds before the limit, with an explanation. See "Tests that hang" in the Testing guide.

### Changed

- **A deadlocked test fails after 30 seconds instead of 5 minutes, and a timeout says where the test was.** A task blocking its thread used to count as busy for as long as it hung. Now it only counts while it uses the CPU. Every `[TRAIT timeout]` names the `expect`, `require`, `settle` or `waitUntil` the test was waiting in, and any model task that is blocked. A task that deliberately blocks its thread for more than 30 seconds without using the CPU now fails the test.
- **Test limits adapt to a busy machine by themselves.** "Nothing happened for 30 seconds", and the quiet time before an unmet `expect` fails, now count only while the machine gives the test its turns. An overloaded machine gets longer, and a test that is stuck still fails quickly on an idle one. `SWIFT_MODEL_TIMEOUT_SCALE` still works, but try without it.

### Fixed

- **A test could deadlock when a dependency model wrote state in its `onActivate()`.** A dependency model is set up on first use, with the model tree's lock held. A write in its `onActivate()` then waited for the test's own lock, while a model task writing on another thread held that lock and waited for the tree's. The setup now takes the locks in the same order as every other write. Tests only: apps don't have the second lock.
- **`settle()` waits for main-actor work when the main thread is busy.** SwiftModel can count a test model's background work, but not its main-actor jobs, so it waited for 30 ms of silence instead. On a loaded machine a `@MainActor` task, or a task that calls a main-actor function, could be held back for longer than that, and `settle()` returned before it had run. A failing `expect` had the same flaw, with a silence of 2 seconds. Both now go through the main queue before they decide. Tests need no change.
- **`node.forEach` with both `cancelPrevious: true` and `isDetached: true` ignored `isDetached` for the task that reads the sequence.** That task inherited the caller's actor and task-local values, while the task running the closure was detached. Both are detached now, as in `onChange`.
- **A test that opens many `withModelTesting` scopes one after the other could time out as doing nothing.** The work in the inner scopes now counts as progress of the test around them.

---

## [1.13.2] — Fix a crash when a child model is replaced while its parent is removed

### Fixed

- **Replacing a child model while its parent was being removed could crash.** When one task assigned a child-model property just as another removed the model holding it, debug builds stopped in `AnyContext.removeChild`. Release builds carried on, but attached the new child to a model that was already gone. Such a write now has no effect, like any other write to a removed model.

---

## [1.13.1] — Fix a memoize that could keep an old value

### Fixed

- **A memoize could keep an old value for good when a dependency changed during its first evaluation.** New in 1.13.0. The change starts a background re-evaluation, and if that one overtook the first evaluation at the wrong moment, the first evaluation found nothing stored, took the memoize for removed, and cancelled its tracking. The value stored right after was then never updated again. The window is very small, but it exists in apps as well as in tests.

---

## [1.13.0] — Clearer reports for common mistakes, faster reads and removals, memoize fixes

### Added

- **`@Model` reports two mistakes it can see in the declaration.**
  - **`@Dependency` or a SwiftUI/Combine property wrapper on a property** (`@State`, `@Published`, `@AppStorage`, …) is now one clear error. For `@Dependency` it suggests `@ModelDependency`. These never compiled, but the compiler's errors came from inside the macro expansion ("value of type '_State' has no member …").
  - **An `onActivate` that SwiftModel never calls** is now a warning. That covers one that is `async`, `throws`, `static`, takes parameters or returns a value, and a near miss such as `onActivated()`. These compiled silently and simply never ran.
- **Reading a removed model after its state was reset is reported.** Outside tests, a removed model reads its last state for 2 seconds, and then its state is reset to the one it was anchored with. A read after that silently got the initial values, not the last ones. It is now reported, once per model type and property, with the time since the removal, for example "Reading a removed `Row` model (`title`) 3.4 s after its removal". Code that outlives a model (a delayed callback, a sheet still showing a deleted item) should check `isAlive`, or read the model that replaced it. Tests release a removed model at the end of the test scope instead, and never report this.

### Performance

- **Environment, preference, `isAlive` and memoize reads cost a third to a fifth of what they did.** Each read registers with the observation registrar on every model it visits, and that needs a key path per model and key. Building one (`_swift_getKeyPath`) was most of the read's cost, and it was paid on every read, whether anything was observing or not. The key paths are now built once per model and key and kept. The environment lookup also takes one lock per level instead of two, and allocates nothing on a plain chain of models. Release benchmark, 5-level tree, nothing observing: an environment read at the leaf went from about 20 µs to 6 µs, a preference read at the root from about 10 µs to 5 µs, and `node.isAlive` from about 2 µs to 0.4 µs. What is observed, and when observers fire, is unchanged.
- **Removing many models in one write is linear instead of quadratic.** Each removed child updated the stored position of every sibling after it, taking a lock per sibling, so clearing a list of N models cost O(N²): 10,000 rows took about 1.7 s in a release build. The removed models now leave their parent in one pass, and the remaining siblings are updated once. Clearing 10,000 rows now takes about 70 ms.
- **A removed model's release no longer starts a task.** Outside tests, a removed model keeps reading its last state for 2 seconds, and then its state is reset. Each removal used to start its own task for that, which held the model's internals in memory for the 2 seconds. Removals now share one queue that holds neither. The 2-second rule is unchanged.

### Fixed

- **A frozen copy can't change after it is made.** Before 1.0.0, a frozen copy was a plain value copy. When 1.0.0 moved a model's state into a shared object, frozen copies kept rejecting writes from your code ("Modifying a frozen copy … is not allowed"), but SwiftModel's own test harness got a back door: while it updated its record of the last state, any frozen copy accepted writes. Only the harness's own record is written that way now. Every other frozen copy (the ones you get from `frozenCopy`, diffs, undo, and the harness's copies of recorded values) is immutable once built, and an internal write to one is reported as a SwiftModel bug.
- **Reports about how code used a model no longer stall an app.** Since 1.10.0, a report such as "Calling `task` on an unanchored node" or "Modifying a frozen copy" names the calling stack, and building it symbolicated and demangled every frame of the stack. In a Debug build of an app with a 150-frame-deep stack (a SwiftUI gesture handler), that took about 100 ms per report, so an app that hit such a report on every touch felt slow. The stack is now resolved only until its six reported frames are found (about 10 ms the first time a call site reports), and a repeat report from the same call site reuses the result (about 55 µs). The report text is unchanged.

- **Three memoize races that left a memoize wrong.**
  - **`resetMemoization` during a background re-evaluation** could leave the memoize stale for good. A re-evaluation already running when the reset landed stored its result as a new cache entry with no tracking behind it, so no later change to its inputs reached it. A guard meant to prevent this had never worked.
  - **A model removed during its memoize's first evaluation** kept a cache entry, and the tracking behind it, on the removed model.
  - **The first read of a memoize with `debug:` set** in a SwiftUI body or `withObservationTracking` made the reader depend on the memoize's inputs, not just its value. A change to an input that left the value the same still re-rendered the view, once. Debug builds only.
- **A memoize that reads a memoize on another model no longer leaves a link behind when its model is removed.** The memoize it read kept the link (a closure, and an extra dirty mark on every change) until that memoize's own model went away. Rows whose memoizes read a parent's memoize added one more link with every row that was added and removed. The link is now removed with the reader's model.

### Documentation

- **New page: [When is a model alive?](Docs/ModelLifetime.md)** It covers the three states (initial, anchored, removed), what works in each, the 2-second window after removal, frozen copies, and what to use for code that outlives a model.

---

## [1.12.0] — One internal observation tracker, undo backend and child-binding fixes

### Changed

- **`Observed`, `onChange`, `memoize` and the other internal observers use one tracking mechanism on every OS.** On iOS 17, macOS 14 and later they used to track through Apple's `withObservationTracking`, with a second tracker running beside it to cover what that one missed. They now track through SwiftModel's own access tracking only, as they already did on earlier OS versions and with `.disableObservationRegistrar`. The observation registrar is still updated on every write, so SwiftUI views (and your own `withObservationTracking`) see changes as before. In the release benchmarks, setting up an observer takes about half as long, and a write to a property with an `onChange` observer went from about 5.7 µs to 2.0 µs. One behaviour goes with the old path: an observer's closure no longer tracks plain `@Observable` objects (ones that aren't `@Model`). That mix was never supported, and only worked on the newer OS versions.
- **On iOS 16, macOS 13 and earlier, a view that reads a stale memoized value no longer gets a change notification during its own render.** As on newer OS versions, the recomputed value is stored quietly and the scheduled update delivers the change (with coalescing on, the default).

### Fixed

- **A write through a model that a `memoize` returned now reaches the test harness.** A memoized lookup that returns a model, such as an ancestor found with `node.mapHierarchy`, kept the memoize's internal observer attached to the cached value. A later write through it then bypassed `ModelTester`: `expect` failed with "A write reached the model without notifying the tester". This happened on iOS 16, macOS 13 and earlier, and with `.disableObservationRegistrar`; with the change above it would have happened everywhere.
- **An undo backend set after anchoring now works.** The `UndoManager` recipe in `Undo.md` sets `model.node.undoSystem.backend` from a view's `.task`, after the model is active. That line didn't compile, and setting the backend some other way after activation recorded nothing, because `trackUndo()` and `canUndo`/`canRedo` read the backend only once, when they activated. `backend` is now an observed property: set it when anchoring or later, and replace it whenever. Undo history starts when a backend is set (changes made before that are not recorded), later changes go to the current backend, `canUndo` and `canRedo` follow it, and setting `nil` stops recording.
- **Docs that described behaviour the library doesn't have.** `Dependencies.md` said `@ModelDependency` puts the dependency in the memberwise initializer (it is a computed property, so it can't), and that a dependency model deactivates when its last reader goes (a default one lives until the root goes; an injected one goes with the model it was injected into, which tests now pin). Also fixed: stale `model.cancelAll(for:)` and `model.task` examples, a link to a removed `onChange(capture:perform:)`, and two comments on `ObservedModel.debug` that disagreed about what stays after the call is removed.
- **A write through a binding to a child model now replaces the child.** `$model.child.wrappedValue = other` (and `$model.binding.child`) did nothing for a non-optional child held in a writable property, while optional children and arrays of children already wrote. It now assigns the property like any other write. Writing the same child is no change, so derived bindings such as `$model.child.title` behave as before. Bindings to a computed or `let` child still only derive, and `$model.binding` is documented as a handle: the model itself can't be replaced through it.

### Deprecated

- **Setting `ModelUndoSystem.canUndo` and `canRedo`.** They follow the backend's stack, and a write was overwritten by its next change. Read them as before; set the backend instead.

---

## [1.11.0] — Deprecations ahead of 2.0

These deprecations prepare for 2.0, which only removes what 1.x has deprecated. Every deprecated spelling keeps working until then, and its warning offers a fix-it where Swift can.

### Added

- **`node.setPreference(\.key, value)`** writes this node's contribution to a preference, next to the existing `node.removePreference(\.key)`. An overload takes a `PreferenceStorage` value directly.

### Changed

- **The API docs no longer list plumbing.** `ModelTester` (SwiftModel's own test harness, with no public initializer), `ContextStorage`, `StoragePropagation` and `ModelNode.init(_$modelContext:)` are hidden from the generated documentation. `ModelTester` becomes internal in 2.0; use `@Test(.modelTesting)` with `withAnchor()`.
- **The docs explain when reactive helpers wait and when they restart.** By default `onChange` and `forEach` let a running closure finish before handling the next value; `task(id:)` and `cancelPrevious: true` cancel it instead. They also say why the several-value `onChange` passes only new values (a Swift compiler limit), and why `observeModifications()` is on the model rather than on `node`. `settle()`'s documentation no longer claims that `expect` waits for spawned tasks to start.

### Deprecated

- **The exhaustivity passed without a label**: `.modelTesting(.off)` and `withModelTesting(.off) { … }`. Write `.modelTesting(exhaustivity: .off)` and `withModelTesting(exhaustivity: .off) { … }`, which do the same.
- **`nanosPerSecond`**. Use a `Duration`, such as `Task.sleep(for: .seconds(1))`, or write `1_000_000_000`.
- **`withAnchor(function:)` and `returningAnchor(function:)`**. The argument was never needed. Remove it. The plain `withAnchor()` and `returningAnchor()` no longer show it.
- **`ContextStorage`'s public initializers**. Declare a `LocalStorage`, `EnvironmentStorage` or `PreferenceStorage` instead. `ContextStorage` and `StoragePropagation` are the machinery underneath them and become internal in 2.0.
- **`ModelContext`, `ModelContextAccess`, `ModelContextUpdate`, `ModelVisitor` and `ContainerVisitor`** are renamed with a leading underscore (`_ModelContext` and so on). They exist only for code the `@Model` macro generates, which now uses the new names. The old names are deprecated aliases.
- **`Cancellable` is renamed `ModelCancellable`**, in line with the library's other `Model…` types. `node.task`, `forEach`, `onChange` and the other helpers return one. The old name clashed with Combine's `Cancellable` in any file that imports both, so a stored handle had to be written `SwiftModel.Cancellable`. `Cancellable` stays as a deprecated alias with a fix-it, so existing stored properties and conformers keep compiling.
- **Assigning through `node.preference`** (`node.preference.badgeCount = 3`). Reading `node.preference.badgeCount` returns the aggregate over the node's subtree, but assigning set only this node's contribution, so `node.preference.badgeCount += 1` silently stored the aggregate plus one as this node's share. Write with `node.setPreference(\.badgeCount, 3)` instead. Reading is unchanged.
- **The event streams are renamed `events(…)`, with labels that say what they filter.** They return a stream of many events, and `of:` (one event value) was easy to mix up with `ofType:` (a type). The old names are deprecated with fix-its:

  | Before | After |
  |---|---|
  | `node.event()` | `node.events()` |
  | `node.event(ofType: AppEvent.self)` | `node.events(ofType: AppEvent.self)` |
  | `node.event(fromType: Child.self)` | `node.events(from: Child.self)` |
  | `node.event(ofType: E.self, fromType: Child.self)` | `node.events(ofType: E.self, from: Child.self)` |
  | `node.event(of: .saved)` | `node.events(matching: .saved)` |
  | `node.event(of: .saved, fromType: Child.self)` | `node.events(matching: .saved, from: Child.self)` |

---

## [1.10.4] — Racy-read check no longer deadlocks tests

### Fixed

- **Tests no longer hang when a dependency model starts a task as it activates.** Since 1.10.0, the `.racyReads` check (on by default) took the test's lock whenever a model task started. A dependency model is set up and activated with the model tree's lock held, so a task started in its `onActivate` took the test's lock after the tree's lock. The model's own writes take them the other way round, and the test body and those writes could each wait for the other forever. The test then hung until something outside killed it (xcodebuild's 180 s per-test allowance in a downstream app). The racy-read bookkeeping now has a lock of its own that nothing else waits behind. Turning the check off (`SWIFT_MODEL_DIAGNOSTICS=-racyReads`) was the workaround and is no longer needed.

---

## [1.10.3] — A stall watchdog for hung test processes

### Added

- **A stall watchdog for test processes that hang.** With `SWIFT_MODEL_STALL_SAMPLE_DIR=<directory>` set (macOS), a thread outside the Swift concurrency pool runs `/usr/bin/sample` on the test process and writes the call stacks of every thread to that directory when a `.modelTesting` test has run for `SWIFT_MODEL_STALL_SAMPLE_SECONDS` (default 90), or the cooperative pool or the main queue has stopped answering. A `[TRAIT timeout]` also writes one. It gives a hang that something outside kills (xcodebuild's per-test allowance, a CI step timeout) the stack capture it would otherwise lack. Off by default. See "Tests that hang" in `Docs/Testing.md`.

---

## [1.10.2] — TestClock.advance delivers every tick

### Fixed

- **`TestClock.advance` no longer skips a timer's ticks.** Since 1.10.1, `await clock.advance(by: .seconds(6))` could deliver only some of a 1-second timer's six ticks, because the clock moved on before the woken timer had slept again. The clock waits for that through `Task.megaYield`, whose background-priority yields 1.10.1 started running at default QoS, so they could finish first. Under `.modelTesting`, a low-priority task now waits until the test's own model work is idle, as it effectively did before, but by rule rather than by thread scheduling, so it holds on a loaded machine too. The Standups example's `RecordMeetingTests` failed about once in 700 runs.

---

## [1.10.1] — Low-priority test work no longer starves

### Fixed

- **A test no longer hangs when the machine starves low-priority work.** Under `.modelTesting`, a plain `Task {}` started with `.background` or `.utility` priority (or a hop out of one) ran at that QoS, and the test waited on it. On a saturated machine, background work can wait for minutes: a downstream app's test hung until the CI runner's 180 s per-test allowance killed it, with no `[TRAIT timeout]` report, because the queued job counted as activity. Such jobs now run at least at default QoS while a test waits on them, level with the cooperative pool and never above it. The common source is `TestClock.advance` and `ImmediateClock`, which yield through `Task.megaYield`'s background-priority detached tasks. A test whose assertions relied on those yields being slow may now see clock-driven work land sooner. Assert that work in the same `expect` as the state change that triggers it, as the Standups example now does.

---

## [1.10.0] — Racy-read diagnostics and diagnostics as warnings

### Added

- **Reports about how code used a model name the caller, like "Modifying a removed model" does since 1.9.2.** This applies to writes to a frozen copy, reads and writes of a fully destructed model, storing a removed or frozen model in a property, adding an already anchored model, and calling `node` API or reading a dependency on an unanchored node. Each report names the property when there is one, the model work it ran in (the `node.task` or `forEach`, its model and call site), and on Apple platforms the calling stack with SwiftModel's own frames dropped. Inside model work that has a call site, the issue is now recorded at that call site instead of inside SwiftModel, so Xcode and the test log point at your code.

- **Test diagnostics: `.modelTesting(diagnostics:)` and `withModelTesting(diagnostics:)`.** `ModelTestingDiagnostics` is an option set of extra reports that never fail a test: each is recorded as a warning (a known issue under XCTest), so a report stands out instead of joining the known issues. `.skippedAssertions` reports what the categories the test's exhaustivity leaves out would have reported, so a suite at `exhaustivity: .off` can see what it misses. `.settleDiscards` reports what each `settle()` discards when it resets the exhaustivity baseline, at the `settle()` call, whatever the exhaustivity. `.all` turns on both. A scope changes the enclosing scope's diagnostics: naming one adds it, `.removing(_:)` takes one away and `.off` turns them all off. See [Testing](Docs/Testing.md#seeing-what-exhaustivity-skips).
- **Test diagnostics for reads that race the model: `.racyReads`, on by default, and `.readsAfterSettle`.** `.racyReads` reports a read the test made outside an `expect`, `require` or `settle` predicate while the model still had work running, which that work then changed before the test's next assertion: a `#expect` that passes or fails by timing. A read counts as the test's through a property, a computed property, a model method, a handle kept from before the model was added to the tree, or node storage (`node.local`, `node.environment`); reads by an action that also writes or starts model work, and by model code the framework or an awaited model method runs on the test's task, don't. `.readsAfterSettle` (opt-in) reports a read right after a `settle()` in the test body, a style check that the assertion belongs in `expect`; a `settle()` in a helper doesn't count. Both are warnings that never fail a test, and need macOS 15 or the matching releases of the other Apple platforms. Turn `.racyReads` off for a test with `.modelTesting(diagnostics: .removing(.racyReads))`, or for the process with `SWIFT_MODEL_DIAGNOSTICS=-racyReads`; the variable starts from the defaults and also accepts `none`. The `settle()` functions take a `function:` argument (defaulting to `#function`) to tell a helper's settle from the test's. See [Testing](Docs/Testing.md#reads-that-race-the-model).
- **The exhaustivity audit records where a write sits relative to the models the test asserted on.** Findings carry `"scope": "asserted" | "below_asserted" | "outside" | "none_asserted"` and `"lineage"` (ids of the written model and its ancestors), and each test ends with an `"asserted"` line listing the models it asserted on. A model counts as asserted when an `expect`, `require` or `settle` predicate reads one of its data properties; reading a child model only to reach into it doesn't count. `scripts/exhaustivity-audit-summary` shows how many tests would still fail if the check covered only the asserted models or their subtrees. This measures whether scoping exhaustivity to what a test is about would make it usable for integration tests.

### Changed

- **The exhaustivity audit is a diagnostic: `.exhaustivityAudit`.** Turn it on for the process with `SWIFT_MODEL_DIAGNOSTICS=exhaustivityAudit` or for one suite or test with `.modelTesting(diagnostics: .exhaustivityAudit)`, and send its lines to a file with `SWIFT_MODEL_DIAGNOSTICS_LOG`. It still only measures and never records an issue, so `.all` leaves it out. `SWIFT_MODEL_EXHAUSTIVITY=audit` and `SWIFT_MODEL_EXHAUSTIVITY_LOG` keep working. See [Testing](Docs/Testing.md#measuring-what-exhaustive-testing-would-report).
- **The Testing guide now says when to use full exhaustivity.** Keep it for tests of one model or a small feature. For integration tests that anchor a large root, turn it off at the suite level and assert what the test is about, or narrow it. See [Unit tests and integration tests](Docs/Testing.md#unit-tests-and-integration-tests).

---

## [1.9.2] — Removed-model write diagnostic

### Changed

- **"Modifying a removed model" names the writer.** The issue is recorded inside SwiftModel, so its location said nothing about who wrote. It now names the property written, the model work the write ran in (the `node.task` or `forEach` that issued it, its model and call site), and on Apple platforms the calling stack with SwiftModel's own frames dropped. It also points at `node.ifAlive` for writes that may come after the removal.

---

## [1.9.1] — Exhaustivity .off performance fix

### Fixed

- **A passing `expect` no longer does exhaustion work that `exhaustivity: .off` throws away.** Every passing `expect` ran the exhaustion check, which deep-copies the model tree, diffs it, and (since 1.8.0) compares each written value with `customDump`, before the result was dropped because nothing was reported. In large `.off` integration tests with big written values, this made tests slow enough to hit their time limits after updating to 1.8.0. With `.off` the check now only resets its baseline, and the written-value comparison only runs for the areas that are reported.

---

## [1.9.0] — Excluded properties, computed environment and memoize isolation

### Added

- **`@ModelExcluded` excludes a stored property of a `@Model` from the framework systems that would otherwise treat every change to it as significant.** Logs, ledgers, generation counters, a clock's `time` and caches are written by almost every action, so authors turn exhaustivity off for whole suites to cope, which loses all its value. Declare it once on the property instead. A bare `@ModelExcluded` excludes it from **every** system that understands exclusions, **including ones added in later releases**; name the systems to opt out of only those: `@ModelExcluded(.exhaustivity)`, `@ModelExcluded(.undo, .modifications)` (`ModelExclusion`). `.exhaustivity`: an unasserted write is never reported, at any exhaustivity, including under `.transitions`, the same as for a `private` property; the property is tracked as usual and `expect { model.log.count == 2 }` still works. `.undo`: `trackUndo()` does not record it (an explicit `trackUndo(\.x)` still does). `.modifications`: `observeModifications()` does not fire for it. `@Model` copies the attribute's arguments into the generated `visit`, so the flags are type-checked rather than parsed. It is a compile error on a computed or `let` property, outside a `@Model`, or with `@ModelRef` / `@ModelDependency`, and a warning on a `private` property that names only `.exhaustivity`. See [Testing](Docs/Testing.md#excluding-bookkeeping-properties).
- **Computed environment: `ComputedEnvironment` keys provided by `@Provides` properties.** An environment value that only mirrors a model property used to be copied in by an observer (`node.forEach(Observed { widthPerTime }) { node.environment.widthPerTime = $0 }`). The copy lagged the property, because the observer runs asynchronously, and exhaustivity reported every copy as an unasserted write on top of the property itself. Now declare `var widthPerTime: ComputedEnvironment<Double> { .init(defaultValue: 1) }` on `EnvironmentKeys` and mark the property `@Provides(\.widthPerTime)`, a stored or computed instance property of a `@Model`, private or not. A descendant's `node.environment.widthPerTime` evaluates the property on the nearest model that provides the key (the default when none does). Nothing is stored, so the read is never stale, it depends on the property like any other read, and there is nothing extra for a test to assert. A computed key has no setter; a subtree overrides it by providing it again further down. `@Model` generates the registration, so the key path and the property's type are checked by the compiler. A key provided twice in one model, `@Provides` outside a `@Model`, on a static property, or with `@_ModelIgnored` (which is not observed) is a compile error. See [Hierarchy](Docs/Hierarchy.md#sharing-values-across-the-tree).
- **Storage keys take `excluded:`**: `LocalStorage`, `EnvironmentStorage` and `PreferenceStorage` accept `excluded: ModelExclusion` (`.init(defaultValue: 1, excluded: .exhaustivity)`). Exhaustivity and `observeModifications()` honour it; undo does not track storage, so `.undo` is a no-op there. It is not part of the key's identity.
- **Test-side `excluding:` / `including:` for exhaustivity**, at three levels: `@Suite(.modelTesting(excluding: \EditorModel.lastOriginSample, \EnvironmentKeys.widthPerTime))`, `@Test(.modelTesting(including: \Player.scenarioLog))` and `withExhaustivity(excluding:including:) { }`; an inline `withModelTesting(excluding: [...], including: [...]) { }` scope takes them as arrays and inherits the enclosing scope's lists. `\SomeModel.property` names the property on every instance of that model type, `\EnvironmentKeys.x` / `\LocalKeys.x` / `\PreferenceKeys.x` a storage key on every model; key paths of different models mix freely. The innermost scope that names a property wins, `including:` overrides an outer `excluding:` as well as `@ModelExcluded` and a key's `excluded:`, and nested traits stack. A project can define its standing exclusions once as a trait (`extension Trait where Self == ModelTestingTrait { static var appDefaults: Self { .modelTesting(excluding: …) } }`).
- **The exhaustivity audit records which activation caused a write.** Findings carry `"origin": "root_activation" | "added_activation"` (`null` when the test made the write) and `"activated"`, the model whose `onActivate()` was running. Tasks and observers started in `onActivate()` inherit it, and so do models added mid-test, which used to count as the test's own writes. `scripts/exhaustivity-audit-summary` adds a breakdown by origin, origin and epoch split into settle-dropped versus checked findings, and the models activated mid-test that cause the most findings.
- **The exhaustivity audit records what excluded a write.** Findings carry `"excluded": "attribute" | "storage" | "test"` (`null` when reportable), and `scripts/exhaustivity-audit-summary` leaves excluded findings out of its counts and reports their share by mechanism.

### Fixed

- **A memoize's first read no longer leaks its inputs to the reader's observation.** The first evaluation of a memoized value (`node.memoize`, `@Memoized`, and so a memoized `@Provides`) set up its own `withObservationTracking` inline, and Observation merges a nested tracking's reads into the enclosing one. So when that first read happened inside a SwiftUI body, an `Observed`, or another memoize, the reader also depended on every model property the memoize read, and the first change to any of them notified the reader even when the memoized value stayed the same. The first evaluation now tracks model reads through the memoize's synchronous shadow subscriptions only, and the re-evaluation they schedule tracks through Observation as before, on the background queue. Reads of plain `@Observable` objects inside a memoize still merge outward on that first evaluation. An observer of a memoized value now hears of a change only through the memoize, after it re-evaluates and only when its value changed.
- **Exhaustivity failures name the right property in a model with `@_ModelIgnored` stored properties.** Every property declared after one was reported under its predecessor's name (`box: 0 → 7` for a write to `second`), because the custom mirror lists ignored properties while `visit` skips them and the name was looked up by visit index. `@Model` now also emits the visited names, in visit order, for such models. The exhaustivity audit's property names had the same error.
- **`trackUndo()` records `private` properties again.** Since the 1.0 `@Model` storage redesign, a property with a `private` getter was silently left out of undo, so undo restored the rest of the model around a stale private value. Privacy only hides a property from exhaustivity; it is undoable like any other unless marked `@ModelExcluded(.undo)`.

### Deprecated

- **`node.trackUndo(excluding:)` and `node.excludeFromModifications(...)`** are deprecated in favour of `@ModelExcluded(.undo)` / `@ModelExcluded(.modifications)` on the property. `trackUndo()` and `trackUndo(\.a, \.b)` ("only these") are not deprecated.

---

## [1.8.0] — Exhaustivity audit and cancelPrevious

### Added

- **Exhaustivity audit.** `SWIFT_MODEL_EXHAUSTIVITY=audit` (or `SWIFT_MODEL_EXHAUSTIVITY_LOG=<path>`, which also turns it on) measures what exhaustive testing would report for a test suite without changing any test outcome. Wherever an exhaustion check runs (after a passing `expect`, at the end of a test) and wherever `settle` resets without checking, it logs what `.full` minus `.tasks` would report, whatever exhaustivity the test has, as JSON lines with the category, model, property path, depth, site, whether the configured exhaustivity reports it too, the phase (activation, before the first assertion, test) and whether the value ended where it began. `scripts/exhaustivity-audit-summary` summarises one or more logs. Nothing is recorded or checked with the variable unset.

### Changed

- **The docs now say which options each "restart on change" API takes.** `Docs/Lifecycle.md` claimed that `task(id:)`, `onChange` and `forEach` share one set of options. They don't: `task(id:)` always restarts on change and has no `cancelPrevious`; `onChange` takes `initial`, `removeDuplicates`, `coalesceUpdates` and `cancelPrevious`; `forEach` takes `cancelPrevious`, with observation options on `Observed(initial:coalesceUpdates:)`. The `onChange` documentation also now explains that `initial` defaults to `true` on purpose, unlike SwiftUI's `onChange`: a model sets up `onChange` in `onActivate` to keep derived state in sync, so it needs the current value too.

### Deprecated

- **`cancelInFlight()` is renamed `cancelPrevious()`, and `cancel(for:cancelInFlight:)` is now `cancel(for:cancelPrevious:)`, so "cancel the previous run" has one name everywhere.** `onChange` and `forEach` already took `cancelPrevious:`. Behaviour is unchanged, and the old `cancelInFlight()` still works but warns, with a fix-it. The `Cancellable` protocol keeps `cancel(for:cancelInFlight:)` as its requirement, so existing conformers compile unchanged. `cancel(for:cancelPrevious:)` is a default implementation that forwards to it. The old requirement can't carry a deprecation attribute, as the forwarding default would then warn itself, so only `cancelInFlight()` is formally deprecated. Prefer `cancel(for:cancelPrevious:)` in new code.

### Performance

- **Cheaper environment, preference, `isAlive` and memoize reads when nothing observes.** Each of these reads built several generic key paths with subscript arguments (instantiated through `_swift_getKeyPath`, the dominant cost) before the access hooks decided there was no active access to hand them to. The key paths are now built only when an observer, `TestAccess` or gap shadow actually consumes them, and the typed-path and stored-value work is skipped when no access is active. On a 5-level tree with nothing observing, an environment read at the leaf drops from ~39 μs to ~19 μs, a preference read from ~16 μs to ~10 μs and `node.isAlive` from ~3.2 μs to ~2 μs. Behaviour with an active access is unchanged.

### Fixed

- **Exhaustivity no longer reports writes that changed nothing.** A write of a value equal to the one it replaced (`closedSessions = [:]` on an empty dictionary) was listed under "Modifications not asserted" when the property's type is not `Equatable` (a dictionary or array of non-`Equatable` values): observation skips an `Equatable` property's equal writes, but there was no value to compare for the rest, and the exhaustion check reported every recorded write. It now compares each property's net change since the last assertion (with `customDump`, child identities included, so a child replaced by an equal-looking new instance is still reported) and ignores a property that ended where it started, even through intermediate writes (`[:]` → `[a: 1]` → `[:]`). With `.transitions`, which asserts the sequence, an equal write is not queued as a transition, but a round trip is still two transitions.

---

## [1.7.1] — Dependency reads racing a removal

### Fixed

- **A dependency read racing its model's removal no longer reports or returns the default value.** A read on another thread (a detached task, an observer re-evaluating) could see the model as not yet removed and then find its context already released by the removal, so it reported "Accessing dependency … on an unanchored node … (it was already removed …)" and returned the dependency's default instead of the value the tree used. It now answers like any other read of a removed model: silently, with the dependencies its tree used.

---

## [1.7.0] — Single ownership

### Added

- **`ModelOption.singleOwnership` gives every model a single owner, as SwiftModel 2.0 will by default.** Anchor with `withAnchor(options: .singleOwnership)` (or `returningAnchor(options:)`). A model's owner is the property that first holds it. A model stored in a second owning property only points at it, from the moment it is stored: it never keeps it alive or decides where it sits, so when the owner removes the model, it is removed. Once the write or its `node.transaction` completes, that is reported as an issue naming both places and suggesting `@ModelRef`. A model owned by another anchored tree and stored in this one is reported and only pointed at too. Each issue is reported once per anchored tree; it fails a test, and shows as a runtime warning in an app. Moving a model inside one `node.transaction`, adding it to its new place and removing it from the old one in either order, moves it: the new place takes it over, so it never has two parents and is never removed in between. A model removed in a transaction and not stored again is removed when the transaction ends. Dependency models are never children of the models that read them: a default one (`liveValue`/`testValue`) sits at the root and takes the root's dependencies wherever it is read first, and one injected with `withDependencies` sits at the injecting model's parent, takes the dependencies of that parent and of the layers up to and including the one that injected it (not later ones), and lives as long as that model. One instance injected in several models in one change (one anchoring or one write) sits where they meet, their nearest common ancestor, takes that ancestor's dependencies (not the injectors' own), and lives while any of them is there. Reading a dependency that one of those models, or a model between it and where they meet, overrides is reported as an issue, since it doesn't see that override. Injecting an instance that is already live only refers to it: it doesn't keep it alive. A property that stores a dependency model only points at it too. The environment variable `SWIFT_MODEL_OWNERSHIP=single` turns the option on for every tree in the process, and also logs the audit's other findings. `ModelOption` is now public with this one option; the others stay internal.

### Changed

- **The example apps are built and tested in CI.** A new `Examples` job runs each app in `Examples/` with `xcodebuild test` on macOS, through `scripts/test-examples`, which also works locally. The Standups example had stopped building: it still asked for swiftui-navigation 1.x, whose last release doesn't compile against current swift-case-paths. It now uses swift-navigation 2.x, the same library under its new name, with no source changes.

---

## [1.6.1] — `@Memoized` requires swift-syntax 604

### Fixed

- **`@Memoized` failed to compile when the app resolved swift-syntax 603: "declaration is not a type with an optional code block".** Only swift-syntax 604 (Swift 6.4's) can expand a body macro on a computed property or getter, but 1.6.0 still accepted swift-syntax from 600. An app whose Package.resolved already held 603.0.2, as one downstream app's did, kept it and could not use `@Memoized` in either form. SwiftModel now requires swift-syntax 604.0.0 or later (below 605), so the resolver moves such an app to 604. Swift 6.4, which 1.6.0 already requires, ships with 604.

---

## [1.6.0] — Ownership audit, `@Memoized` and Swift 6.4

### Added

- **`@Memoized` caches a computed property with `node.memoize`, keyed by the property's name.** `@Memoized var sorted: [Item] { items.sorted() }` expands to `node.memoize(for: SwiftModel._MemoizedKey("sorted")) { items.sorted() }`, so two memoized properties never share a cache, and none shares one with a `memoize(for:)` call. It can also be written on the getter, `var sorted: [Item] { @Memoized get { … } }`. `@Memoized(debug: .triggers())` passes debug options through, as `memoize(for:debug:)` takes them. A cached read is about 5% cheaper than with the key-less `memoize { }`'s call-site key. A key path key measured about 10% more expensive than the call-site key, which is why the key is the name.

- **`node.isAlive` tells whether a model is anchored and not removed.** It is `false` before anchoring and after removal, and it is observed like a property, so a view, `Observed` or `onChange(of:)` updates when the model is removed. It matches `$ref.isAlive` on a `@ModelRef`, so a model and a reference to it use the same word. Use it for display and observation; to act on a model only while it is alive, use `node.ifAlive`.

- **An ownership audit finds the code that SwiftModel 2.0's single ownership will treat differently.** In 2.0 every model has one owner, and other places point at it with `@ModelRef`. Run with the environment variable `SWIFT_MODEL_OWNERSHIP=audit` and SwiftModel logs, once each, to standard error: a model held by two or more properties once a write or its `node.transaction` completes (naming both, e.g. `SharingEditor.pool` and `SharingShow.pool`); a model anchored in one tree stored in another; a default dependency model first read below a `withDependencies` override, which today takes that reader's dependencies rather than the root's; and one dependency-model instance injected at two models, or a model held by a property that is also injected as a dependency. `SWIFT_MODEL_OWNERSHIP_LOG=<path>` appends tab-separated lines to a file instead, to collect several test processes. The audit only logs: it changes no behaviour and fails no test. Adding a model to its new place and removing it from the old one inside a single `node.transaction` is not reported. Across SwiftModel's own suite it reports only tests written to exercise sharing.

### Changed

- **SwiftModel requires Swift 6.4 (Xcode 27) or later.** `swift-tools-version` is now 6.4. `@Memoized` attaches a body macro to a property, which earlier compilers reject. CI builds and tests with Swift 6.4.2 on Linux, Android and WASM, and with the latest Xcode on macOS. Apps that ship a prebuilt framework built with SwiftModel are unaffected for their own consumers, as long as SwiftModel stays out of the framework's public interface.

- **Storing a removed model now explains itself.** The issue used to read "It is not allowed to add a destructed nor frozen model to …", using internal words. It now says that a removed model can't come alive again, and suggests storing a new model or pointing at the removed one with `@ModelRef`.

### Deprecated

- **The key-less `node.memoize { … }` is deprecated; use `@Memoized` or `node.memoize(for:)`.** It keyed the cache by its call site, so a helper called with different arguments returned the first call's result, and two calls on one line shared a cache. For a whole computed property, write `@Memoized var x: T { … }`. Anywhere else, pass a key built from what the value depends on: `node.memoize(for: query) { … }`. In a large downstream app's editor every key-less use is a whole computed-property getter, which `@Memoized` replaces one for one. The key-less overloads will be removed in 2.0.
- **`node.resetMemoization(for:)` is deprecated; read a counter in the memoized body and increment it.** Reset dropped the cache and its subscription without notifying observers, so a view showing the value kept the old one until something else made it re-read. A tracked counter (`var revision = 0`, read in the body, `revision += 1` to recompute) marks the value dirty and notifies observers like any other change. In a large downstream app its only use reset a `memoize(for: segment.id)` cache whose body read the segment's comments from its argument, which isn't tracked; a key covering those inputs removes the need. It will be removed in 2.0.

---

## [1.5.0] — References to models owned elsewhere

### Added

- **`@ModelRef` declares a property that points at a model owned elsewhere: `@ModelRef var hovered: (any EditableItem)?`.** Storing a model in a `@Model` property makes that property its owner, so state that only refers to a model living somewhere else (the hovered, selected or inspected item) became a second parent. When the real owner removed the model, the referring property kept it alive with no ancestors from its real place in the tree; in a downstream app's editor that showed up as 14 "read with no ancestor of the expected type" issues once 1.4.0 made `any` properties owning. A `@ModelRef` property never anchors the model, never keeps it alive and never changes its place in the hierarchy. It stays observed like any other property, and reads and writes through it go to the model itself. `$hovered` is the reference itself, a new `ModelRef` value: `isAlive` (observable), `alive` (the model, or `nil` once removed; the elements still alive for a collection) and `ifAlive { }`, which follows `node.ifAlive`'s rules. A removed model may be stored, which an owning property refuses, and a reference to a model nothing owns yet becomes alive once an owner anchors it. It works for concrete, optional, `any` and collection types, in `@Model` types and in plain structs; where an attribute cannot go, such as an enum payload, use `ModelRef<SegmentModel>` directly. References compare and hash by the identity of the models they point at. Converting that editor's hover, inspect and drop holders from wrapper structs to `@ModelRef` passed its 1,287 editor tests and its UI scenarios.

### Changed

- **The `@Model` documentation no longer suggests `@ModelIgnored`**, which is internal (`@_ModelIgnored`) and also stops observation. It now points to `@ModelRef` for properties that should not own the model they hold.

---

## [1.4.2] — memoize on an unanchored model is a silent computed property

### Changed

- **`node.memoize` on a model that was never anchored no longer reports an issue.** It already returned the uncached `produce()` result; it now does so silently, like a plain computed property and like `node.local`, `node.environment` and `node.preference` reads. Before, every read reported "Calling memoize on an unanchored … node is not allowed and has no effect", although the read did return the right value, so code shared between anchored and unanchored models had to guard each memoize. Operations that do nothing without a context (`forEach`, `task`, `send`, …) and dependency reads (which fall back to the default value) still report.

---

## [1.4.1] — Collections of child models behind a protocol

### Added

- **Collections of child models behind a protocol: `var overlays: [any Overlay]`, `[Key: any Overlay]`, `[(any Overlay)?]`, where `protocol Overlay: Model`.** Each model in the collection is a full child, as for a single `(any Overlay)?` since 1.4.0. Appending anchors and activates it, removing or replacing it removes it and cancels its tasks, and reordering keeps the live children. Its events reach the parent, and frozen copies and undo cover it. Any `MutableCollection` and `Dictionary` works. A write costs about twice what it costs for a collection of a concrete model type, because each element is opened at runtime. Debug builds still report other sequences that hold models.

---

## [1.4.0] — Child models behind a protocol

### Added

- **A `@Model` can store a child model behind a protocol: `var overlay: (any Overlay)?` where `protocol Overlay: Model`.** Whatever model the property holds at runtime is now a full child. It is anchored and activated, its reads and writes are observed and tracked by `ModelTester`, its events reach the parent, undo restores it, and replacing or clearing it removes the previous child and cancels its tasks. Before, such a property compiled and ran without any diagnostic, but the model in it was never anchored: `onActivate` never ran, the parent's hierarchy queries didn't see it, and writes to it were not observed. The same works for `@ModelContainer` enum case payloads (`case overlay(any Overlay)`) and struct fields. The macros recognise these by the `any` in the declared type. Existential properties that hold plain values (`any Service`, `any Clock<Duration>`) behave as before.
- **Debug builds report a collection of existential models (`[any P]`, `[Key: any P]`), which is not supported yet: the models in it are not anchored.** Before, it failed silently.

### Fixed

- **A hand-written `ModelContainer` no longer traps when it visits an existential element with `visitDynamically(with:at:)`.** For a value typed `any P` that held a model, `visitDynamically` cast the key path to the model's concrete type, which traps with "invalid unsafeDowncast" in debug builds and is undefined behaviour in release builds. The element is now opened and anchored like any other child, so a custom container can hold models behind a protocol.

---

## [1.3.10] — Exhaustivity diffs copy the whole tree

### Fixed

- **An `expect` in a test no longer risks a use-after-free crash while building its exhaustivity diff (`EXC_BAD_ACCESS` in `swift_retain` under `_directRead`, from `customMirror` in `checkExhaustion`).** To walk the model's state outside its lock, the harness takes a deep copy of its recorded state. Only the top model was actually copied, though: every child, collection element and optional child still pointed at the recorded tree's own storage. The harness updates those child nodes in place as the model is written, so a write on another thread could free a value the diff was copying. Frozen copies are now copied all the way down. One visible side effect: the recorded state's children now hold snapshots rather than pointing at the live models, so changes to them are tracked like changes to the top model.
- **A model held by two parents stays one model under `.modelTesting`.** The harness copies the root model before anchoring it, and the shallow copy wrote frozen grandchildren into the unanchored source's own children. A model shared by two parents (for example, a pool held directly and through a child model) was then anchored as two separate models in tests, with writes through one parent invisible through the other. Production anchoring was not affected. Tests that relied on the split may now see the two parents' writers meet on one model.

---

## [1.3.9] — An unmet expect fails on its own test's quiet

### Fixed

- **An unmet `expect` (or `settle { predicate }`) no longer waits silently while other tests are busy.** An unmet predicate used to fail only once the whole test process had gone quiet. So while other tests in the same process kept working, as they do through a parallel run, it waited without a message until they finished, or until an outer per-test kill (such as xcodebuild's execution-time allowance) ended the test first. It now also fails once its own test has been quiet for five grace windows (10 s at the default timeout scale): no work on its executor, no model writes or events, and nothing in its observation queues. Any activity of its own restarts that window, so a slow but progressing test is unaffected. The whole-process check still applies first, so an `expect` whose satisfying work is merely delayed by load still passes.
- **The trait's inactivity cap now fires on an `expect` that never resolves.** While an `expect` waited, the harness's own re-checks of the predicate counted as the test making progress, so the cap's inactivity window never elapsed and only the much later absolute ceiling could end the test. Re-checks no longer count as activity.

---

## [1.3.8] — Lock reads of a removed model in tests

### Fixed

- **Reading a removed model in a test no longer risks a use-after-free crash (`EXC_BAD_ACCESS` in `swift_retain` under `_directRead`).** Under `.modelTesting`, a removed model keeps its last state until the test scope ends, and is then reset to its initial values. By that point the removed model's context has usually been released, and a read with no context took no lock at all. So a read on another thread (a task, a view, a detached reader) could copy a property at the moment the reset freed it. Such a read now takes the model's own lock, which the reset also holds. It only affected tests: in production the reset runs while the context is still alive, and reads already took its lock.
- **Fixed a data race when the test harness installs its global job routing (since 1.3.4).** The hook passes jobs it doesn't route to a hook installed before it (such as ConcurrencyExtras' `withMainSerialExecutor`). It read that previous hook from a global that was written just before the hook was published, with nothing ordering the two. A job enqueued on another thread at that moment could miss the previous hook. ThreadSanitizer reported it intermittently. The previous hook is now a once-initialised constant, read through Swift's one-time initialisation.

---

## [1.3.7] — A model task that loops without end fails fast

### Fixed

- **A model task that loops without end now fails `settle()` and `expect` within seconds, naming the task.** One example is a timer loop (`while … { try await clock.sleep(…); … }`) on a clock whose sleep returns at once, such as an `ImmediateClock`. Such a loop never lets the model go quiet. `settle()` and an unmet `expect` then waited until the trait's absolute ceiling (900 s at CI's timeout scale). Since 1.3.4 this hit any loop that hops through a plain `Task {}`, including the tasks inside async operators. Under `.modelTesting`, each model task (`node.task`, `forEach`, ...) now counts its resumes per call site. When one site starts or resumes more than the runaway bound (50 000) within one wait, and is still running, the wait fails with a message naming the task and its line. It suggests anchoring with a `TestClock`. `settle()` reports it at the `settle()` call; `expect` reports it at the task's own line, and the `expect` fails as unmet. The bound counts work rather than time, the same as `settle()`'s existing runaway check for reactive call sites. So a loaded machine only reaches it later, and a finite loop below the bound is unaffected.

---

## [1.3.6] — Busy loops in plain tasks no longer starve parallel tests

### Fixed

- **Tests with a busy loop of plain tasks no longer slow down or stall other tests running in parallel.** 1.3.4 routes the jobs of a `.modelTesting` test's plain `Task {}`s onto the queue that runs its model work. On Apple OS 27 that queue runs at `.userInitiated`, above the cooperative pool. A test that spun on an `ImmediateClock` in a plain task (about 200k jobs a second) then starved every other test's pool work: URLSession and NIO completions, `Task.sleep` wakeups. A downstream app's backend tests took 20–40 s instead of under 5 s and hit the 30 s trait cap. Routed jobs now run on a queue of their own at their task's priority, which always gets a thread but shares the CPU with the pool rather than preempting it. On Apple platforms that is libdispatch's overcommit root queue; on Linux the drain queue is already default QoS, so nothing changes there. The test body's own task is no longer routed, as it is the one waiting in `settle`/`expect`. Measured on that set of 68 tests (alternating runs): 5.7 s median, against 5.3 s with routing turned off and 20–40 s on 1.3.4.
  - `GlobalJobRoutingTests.routedTaskDoesNotRunAboveItsPriority` fails on 1.3.4/1.3.5; `DrainQueueStarvationTests` checks that routed work still gets a thread while CPU-bound tests fill the pool.
- **`exhaustivity: .off` tests no longer keep every write in memory.** The tester recorded each write to a path until an assertion consumed it, even where nothing would ever read the history. A model writing in a loop grew it without bound, and the end-of-test exhaustion check then dumped every entry. Where neither exhaustivity, transitions nor skipped-assertion display reads a path's history, only its latest write is kept, and dumps nobody sees are skipped.

---

## [1.3.5] — A busy loop left by one test no longer stalls later tests' expect

### Fixed

- **A busy loop that outlives its test no longer stalls later tests' `expect`.** Under `.modelTesting`, an `expect` that isn't met fails only once the whole test process has gone quiet, so that a slow but healthy test elsewhere isn't failed early. A loop that never stops kept the process from going quiet. An example is a timer loop sleeping on an `ImmediateClock`, in a model that something else keeps alive after its test ends. Every later unmet `expect` then hung until the trait's absolute ceiling (900 s at CI's timeout scale), and back-to-back such failures stalled a run for hours. 1.3.4 made this much more likely: it routes the loop's plain `Task {}` jobs onto the test's executor. When a test or `withModelTesting` scope ends, its executor is now retired. It takes no more routed jobs, and its remaining work no longer counts toward other tests' quiet check.
  - The absolute-ceiling message no longer says a deadlock is the only likely cause. It now names a busy loop (for example a timer loop on an `ImmediateClock`) as the other one, and says how to tell the two apart in a `sample`.

---

## [1.3.4] — settle() and expect count plain Task {} work

### Fixed

- **`settle()` and `expect` now wait for work in a plain `Task {}`, including the tasks third-party async operators start internally.** A `Task {}` doesn't inherit the test's executor, so its jobs ran where the test harness couldn't see them. AsyncAlgorithms' `combineLatest`, `merge`, `zip` and others start such a task, so in a chain like `node.forEach(combineLatest(Observed { a }, Observed { b })) { try await clock.sleep(…) }`, `settle()` could return before the sleep was registered. The following `TestClock.advance` then missed it and the test hung. It passed on an idle machine and hung on a loaded CI runner. Under `.modelTesting`, jobs that a test's tasks send to the global executor now run on that test's executor and are counted. App code is unaffected: the routing is installed only in test processes. `SWIFT_MODEL_ROUTE_GLOBAL_JOBS=0` turns it off.

---

## [1.3.3] — faster .modelTesting for large model trees

### Changed

- **`.modelTesting` tests of large model trees run much faster.** The test harness describes every read and write by its key path from the root model, and rebuilt that path, one key-path append per ancestor, on every tracked read and write. Anchoring a ~120-model tree took 0.42 s under the harness against 0.1 s without it. Each model now caches its root paths and drops them when its parents, or any ancestor's children, change. App code doesn't use these paths; it only pays a small stamp update when a child is added or removed. Measured: `deepConcurrentActivationReadAndWriteStaySettled` dropped from 16–21 s to 9–11 s, swift-model's parallel suite from 37 s to 14 s, and a downstream app's editor tests used 24% less CPU (121 s → 92 s).
  - `RootPathsCacheTests` checks after appends, reorders, removals, inserts, moves between properties and nested replacements that the cached paths equal a fresh computation.

---

## [1.3.2] — require no longer fails on slow runners

### Fixed

- **`require` in a `.modelTesting` test no longer fails because the runner was slow.** `expect` takes its verdict from the executor drive: it fails only once the model is quiet and the predicate is still false. `require` still failed after a fixed 5 s × `SWIFT_MODEL_TIMEOUT_SCALE`, so under heavy load it reported "Failed to unwrap" while the task that would set the value was waiting for a thread. It now uses the drive's verdict like `expect`. Without the drive (before macOS 15 / iOS 18, or on WASM) it keeps the fixed budget.
  - `RequireVerdictTests` covers a writer that is busy past the budget and a `require` that can never be met.

---

## [1.3.1] — iOS 16 crash + memoize freshness fixes

### Fixed

- **A memoize could stay wrong permanently if it was first read while another memoize recomputed.** That recompute suppresses dependency tracking, and the suppression also covered the inner memoize's first evaluation, so it registered no dependencies and never updated. This typically hit a memoize that switched to reading a different one, like `useSecond ? secondMemo : firstMemo`.
- **A memoize that reads another memoize is now fresh right after a write.** It used to learn of the change only when the inner memoize's coalesced update ran, so a read in between returned its old value. A memoize that becomes dirty now marks its readers dirty at once.
- **Without a registrar (below iOS 17, macOS 14), a read during another thread's memoize recompute no longer returns the old value.** The recomputing reader marked the memoize clean before it finished, so another thread got the old value as if it were fresh. Concurrent readers may now each recompute until the first result is stored.
  - `MemoizeChainFreshnessTests` covers all three.
- **Reading a live model no longer crashes on OS versions without `ObservationRegistrar` (below iOS 17, macOS 14, tvOS 17, watchOS 10).** Since 1.0.17 a tracked read fetches a registrar token whenever `useObservationRegistrar` is true, but that flag only checked the internal test option, not the OS. On iOS 16 the read therefore reached the `preconditionFailure` at the token's `#available` guard ("observer token requested without an ObservationRegistrar"), in Release builds too. The flag now also requires the OS to have a registrar, so these OS versions use the `AccessCollector` path that `.disableObservationRegistrar` tests already cover. CI does not run an OS without a registrar, so no test here reproduces the crash itself.

---

## [1.3.0] — node.ifAlive for work that may land after its model was removed

### Added

- **`node.ifAlive { … }` runs work the model doesn't own and drops the writes that land after the model was removed.** A write to a removed model has no effect and reports "Modifying a removed … model", since it usually means work outlived its model. Work arriving from outside the model, such as a view's `onDisappear`, a KVO or delegate callback, or a view's `.refreshable`, can legitimately land after the removal, and there was no public way to say so. Checking liveness first would race a removal on another thread, so `ifAlive` decides per write instead. It skips `body` if the model is already removed. Writes in `body` that land on the model after a removal racing it are dropped without a report. It returns `nil` unless `body` ran to the end with the model alive, so a caller can clean up what the model never received. The async version also cancels `body` when the model is removed. Both versions use typed throws, so a non-throwing `body` needs no `try`. Only writes are silenced: starting work on a removed model still reports, and so does a `Task` that `body` starts and that outlives it. In an async context Swift picks the async version even for a synchronous closure, so the call needs `await` there.
  - `IfAliveTests` removes the model from inside `body`, so the race is covered deterministically. It also covers nesting, a leaked `Task`, removal cancelling an async `body`, caller cancellation rethrowing, and a typed error keeping its type.

---

## [1.2.3] — Model work keeps running while test bodies are CPU-bound

### Fixed

- **`settle()` and end-of-test teardown no longer stall while other tests keep the CPU busy.** Under `.modelTesting`, model tasks run on one shared dispatch queue, and `settle()` waits for them. That queue ran at the default QoS, the same as the Swift concurrency thread pool. When CPU-bound test bodies filled that pool, which has one thread per core, GCD gave the queue no thread at all. Model work then made no progress until those tests finished. In a downstream app's test suite (4 workers, under load) a process sampled ~1,000 queued model jobs and no thread running them for 5 s and more, and one test's 0.2 s body spent 30–60 s in teardown. On macOS/iOS/tvOS/watchOS 27 and later the queue now runs at `.userInitiated`, above test bodies, which wait on it. Older runtimes and Linux keep the default. Older Swift runtimes resume a task from `Task.yield` through the cooperative pool before its own executor ([swiftlang/swift#74395](https://github.com/swiftlang/swift/issues/74395)), a hop `settle()` can't see. On macOS 15 a faster queue let that hop outlast `settle()`'s grace, so it returned before child tasks finished. The concurrency runtime ships with the OS, so the gate is on the OS version.
  - `DrainQueueStarvationTests` fills the pool with CPU-busy tasks, then settles a model. Without the fix, settle only returns once the busy tasks reach their 10 s cap (3/3 runs). With it, it returns in under 0.1 s. It runs only where resumes stay on the test executor.

---

## [1.2.2] — A task's catch handler counts as its model's work

### Fixed

- **A `node.task`'s `catch:` handler counts as the model's work too.** It ran outside the task's ownership, so when the model was removed while the handler ran (a load error racing the model's removal), its writes to the model reported "Modifying a removed … model". The body of the same task was already silent. Now the handler is silent as well. It still doesn't run for a task that removal cancelled, as before.
  - `RemovedModelCatchWriteTests` holds the handler until the model is removed. It fails without the fix.

---

## [1.2.1] — Teardown handlers can write to removed models

### Changed

- **A removed model's teardown handlers can write to removed models without a report.** 1.2.0 made writes to a removed model silent when the model's own work was cleaning up (its tasks unwinding, its `onCancel`), but not from its `onTeardown` or the final `.removed` call of its `onSignal` handlers. The same cleanup reported or not depending on which API it used. Now a signal handler's runs count as its model's work, like its tasks, so once the model is removed their writes to removed models are dropped silently.
  - This covers teardown work writing to a peer it captured, which a test often releases first. For example, a flush handler whose `.removed` run kicks a drain on a sender model whose anchor the test dropped when it returned.
  - A handler run on a live model that writes to a removed model is still reported, as is any other work that outlived the model it writes to.
  - `RemovedModelWriteTests` covers both. The teardown test fails without the change.

---

## [1.2.0] — Reading and writing a model after it is removed

### Changed

- **A write to a removed model has no effect and reports, unless it is expected.** Before, a write to a model removed from its tree silently changed its state, and later reads saw a value no tree had. Now the write is dropped and the model keeps reading its last state. It reports "Modifying a removed model" when it most likely is a bug: work that outlived the model (a `Task`, a callback, `onTeardown`, another model's task) and most likely meant to write to the model that replaced it.
  - Silent, because they are expected: the model's own work cleaning up as the removal cancels it (`defer { isLoading = false }` in its `node.task`, `forEach` / `onChange` bodies, `onCancel`), a SwiftUI binding from `@ObservedModel` writing back after its model went away, and writing the value the model already has.
  - A chained write such as `host.child?.value = x` reads the child, then writes into it, and these are two separate steps. If another thread replaces the child in between, the write lands on the removed child, and that is now reported. Wrap the chain in `host.node.transaction { … }` when the child can be replaced concurrently. `PostTransactionActivateTornReadTests` does this now.
  - Dependency models (`static let testValue`) are not affected. A later test re-anchors them, and its dependency setup writes to them before that.
  - Each model task records which model owns it, held weakly, to tell its cleanup apart from other work.
  - `RemovedModelWriteTests` covers each case. The cleanup and binding tests fail without their exemptions.

- **A removed model can be read without reports, and its reads return the tree's values instead of stand-ins.** Reads that reach a removed model are normal: a memoized recompute on a live model iterating a list that still held the removed child, a SwiftUI body rendering once more, teardown work. Before, such a read reported "Calling memoize on an unanchored model", and its ancestor lookups found nothing. A non-optional `node.memoize { ancestor ?? standIn }` accessor then silently returned the empty stand-in, which is wrong data rather than old data. Dependency reads quietly returned the default value instead of the tree's override. Now a model that was in a tree acts as a read-only view of its last state:
  - `mapHierarchy` / `reduceHierarchy` for `.parent` and `.ancestors`, and environment-style lookups, continue from the parent the model was removed from, held weakly, as long as it is alive. The ancestors returned are the live ones. When a whole subtree is removed, its descendants continue from the nearest ancestor that stays in the tree, and skip the removed models in between.
  - `memoize` computes uncached and does not report. That includes the short window where the model is torn down but its context still exists; before, `memoize` could create a cache entry on the dead context there.
  - Dependencies resolve to the values the model's tree used, test overrides included.
  - Effects still report, with the "already removed" hint: tasks, `onChange` / `Observed`, `send`, `signal`, cancellation. `onTeardown`, `onCancel` and `signal(.removed)` handlers can now read their ancestors and dependencies through `node`.
  - A model that was never anchored still reports every node access.
  - **A removed model reads its last state in tests too.** A removed model's state is reset to its initial values at some point, which breaks retain cycles through it, for example a stored closure that captures the model. In production that reset comes 2 s after removal, but in tests it came right at teardown. So tests read initial values where users see the last ones. Under `.modelTesting` the reset now runs at the end of the test scope. Without a test scope, as in plain `withAnchor()` tests, it stays immediate, and so it does for dependency models, since a `static let testValue` is shared by every test. A removed model whose state captures itself stays in memory until the scope ends. The internal `_testing_keepLastSeenAround` workaround is gone.
  - The unreachable last-seen snapshot code (`LastSeenAccess`, unused since the `@Model` layout redesign) is gone. Production's 2 s window is unchanged.
  - `RemovedModelReadTests` covers the read, dependency and teardown cases (all fail without the change), plus a descendant of a removed subtree, and guards that effects and never-anchored models still report.

---

## [1.1.10] — @ObservedModel no longer slows down with the number of live views

### Fixed

- **`@ObservedModel` views got slower the more of them were alive.** Each `@ObservedModel` keeps a `ViewAccess`, an `ObservableObject` with no `@Published` properties. For such an object, the synthesized `objectWillChange` is looked up in a process-wide side table, and each lookup sweeps every live entry's weak reference. SwiftUI reads `objectWillChange` on every `@ObservedObject` update, so each read cost time proportional to the number of live views: ~9 µs at 100, ~87 µs at 1,000, ~370 µs at 4,000. A 400-segment editor spent about 40 % of its main thread in that sweep during a layer switch.
  - `ViewAccess` now stores its own `ObservableObjectPublisher`, about 12 ns per read regardless of view count. `ViewAccessPublisherTests` checks that it stays a stored property.

---

## [1.1.9] — Memoize first evaluation off the tree lock + no quadratic access collection

### Fixed

- **A memoize's first evaluation no longer holds the model tree's lock while `produce()` runs.** The first access to a memoize key set it up inside `context.transaction`, which holds the tree's lock, and called `produce()` there. Any other thread reading or writing the tree waited until `produce()` finished. In a large editor, a background memoize whose `produce()` evaluated a nested memoize for the first time held the lock through about 1.5 s of arithmetic, and the main thread spent a third of a layer switch waiting.
  - The first access now claims the key under the lock and runs the setup without it. A concurrent first access to the same key gets a plain, uncached `produce()`, the same as the existing dirty-cache path. A dependency change that lands before the cache entry exists is counted, so the entry starts dirty and the next read recomputes.
  - `MemoizeFirstEvaluationLockTests` checks that another thread can take the tree lock during the first `produce()` (it couldn't before, every run). It also checks that a change made during the first evaluation leaves the entry dirty or already updated (it didn't with the counting removed).
- **An observation's first evaluation took time quadratic in the number of reads.** Each `onChange`, `Observed` or memoize registers every model read through an access collector. The collector kept its registrations in a dictionary and a set inside `LockIsolated`, whose `withValue` copies the value out and writes it back. So every registration copied both collections whole. Over 4,000 reads, the first evaluation took 192 ms. A memoize's first evaluation runs while holding the model tree's lock, so other threads waited on that lock meanwhile. The background call queue's pending list was grown the same way, one copy per enqueue.
  - A new internal `LockedValue` replaces every `LockIsolated` in the library. Its `withValue` keeps `LockIsolated`'s copy semantics, which tolerate re-entry. Its `withValueInPlace` mutates without copying, and the access collector, the `touch()` observer and the call queues' enqueue use it; their closures never reach the same box again. The first evaluation over 4,000 rows now takes 13 ms, and over 400 rows 1.3 ms instead of 3.1 ms.
  - `SwiftModelBenchmarks --source-keys` includes both cases.

---

## [1.1.8] — Observation key paths no longer collide across models

### Fixed

- **Observation key paths collided across models, which made SwiftUI tracking slow in a large tree.** SwiftModel identifies what a view read by key paths such as `\_StateObserver[environmentKey: key, modelID: id]`. A Swift key path's hash covers only the first argument of a multi-argument subscript, though. So every model reading the same environment, preference or memoize key had the same hash, as did every property of one model and every model's parents path. `ObservationRegistrar` keeps tracked key paths in one dictionary per tree. With 400 rows reading one environment key, each tracking install and cancel walked a 400-long collision chain with `AnyKeyPath ==`. In a 400-segment editor that was most of the main thread during zoom.
  - Each `_StateObserver` subscript now takes one `Hashable` struct argument, so the whole key is hashed. A track, write and cancel over 400 rows reading a shared environment and memoize key went from 124–135 ms to 9 ms.
  - `ObserverKeyPathHashTests` checks that these key paths hash apart across properties, contexts and models. `SwiftModelBenchmarks --source-keys` includes the 400-row case.

---

## [1.1.7] — Fast keyed cancellation + allocation-free source-location keys

### Fixed

- **Cancelling work was slow in a large model tree, and source-location keys allocated on every use.** `Cancellations.unregister` visited every key in its store on each cancel and looked each one up again several times. So one cancel cost a hash of every key filed in that model: 128 µs with 400 keys filed. A 400-segment editor spent most of its main thread there during zoom and drag. Each id now records which keys it is filed under, so unregistering touches only those: 0.5 µs.
  - `FileAndLine`, the default key of `memoize`, context storage and `cancelInFlight()`, built two `String`s on every `==` and hash. It now compares line, column and the literals' bytes (pointer first), and hashes line, column and lengths. That makes hash 280 → 42 ns and `==` 235 → 5 ns.
  - `SwiftModelBenchmarks --source-keys` measures these. `FileAndLineTests` checks that equality is unchanged.

---

## [1.1.6] — Tester no longer drops writes to a model rebuilt at a reused address

### Fixed

- **A tester could ignore writes to a model rebuilt in place.** `TestAccess` drops a write whose sequence number is lower than the last one it recorded for the same context and property. That stops a late notification from overwriting a newer value. The entries were keyed by the context's address and never removed. A model created after another was removed often gets the freed address, and its counter starts again from zero. So its writes were dropped as stale until it had made more writes than the old model had. The live value changed but the tester's recorded value didn't, and `expect` failed with "the tester's recorded state never caught up". Before 1.1.4 that timeout passed silently, after a stall. Downstream this hit a media-player controller that is torn down and recreated.
  - Each entry now holds a weak reference to its context, and an entry whose context is gone is ignored. The once-per-context memoize wake registration had the same flaw (a rebuilt model never got its wake) and is fixed the same way.
  - `ReusedContextAddressTests` rebuilds a child 20 times and expects each new value. Before the fix it failed every round.

---

## [1.1.5] — 1.1.4 `node.transaction` deadlock fix + correct property names after model collections

### Fixed

- **1.1.4 could deadlock a test that ran `node.transaction` through a model's creation handle.** 1.1.4 made a write through a handle with no access fall back to the tree's tester, and that write takes the tester's lock. A transaction decides which lock to take before it starts, but its chain lacked the fallback. So `dup.node.transaction { dup.value = … }` took the context lock first and then waited for the tester lock, while any reader holding the tester lock (an `expect` evaluation, a model task reading state) waited for the context lock. Downstream this hung a stream-environment test every time, on 1.1.4 only.
  - `node.transaction`, and the internal `ModelContext.transaction` / `stateTransaction`, now include the same fallback, so the transaction takes the tester lock before the context lock, the same order as every other writer.
  - `CreationHandleTransactionLockTests` checks that, inside such a transaction, another thread finds the tester lock already held. Before the fix it found the lock free, every run.
- **An exhaustivity report named the wrong property when the model held a collection of models before it.** The name comes from counting the model's properties as they are visited, but a collection of models (`[Item]`, `IdentifiedArray`, a collection of `@ModelContainer` enums) was never counted. Each one shifted every later property's name back by one, so a write to `trigger` after `var items: [Item]` was reported as `Root.items: 0 → 1`. Collections are now counted, so the report reads `Root.trigger: 0 → 1`.
  - `PropertyNameAfterCollectionTests` covers a property after a model array and after a collection of `@ModelContainer` enums. Before the fix, both reported the wrong name.

---

## [1.1.4] — Writes through a model's creation handle reach the tester + model types in issue messages

### Changed

- **Issue messages about a model now name its type, and an "unanchored" report about a model that was removed says so.** Many of these reports surface far from their cause: work that outlives a model, such as an `onTeardown` handler, records its issue in whichever test runs next, at a location inside SwiftModel. Downstream, a teardown handler that read a dependency through `node` showed up as a random failure in an unrelated test. The message only said "an unanchored model node".
  - Unanchored-node calls and dependency reads name the model, e.g. ``Accessing dependency `audioSession` on an unanchored `ItemsModel<Item>` node …``. When the model was anchored once, the message adds that it was already removed, and that work outliving a model must capture what it needs instead of using its node.
  - Writes to frozen copies or destructed models, reads from fully destructed models, adding an anchored, frozen or destructed model, a second `trackUndo()`, recursive dependencies, a model collection that isn't a `ModelContainer`, and `didSend` on a model outside a tester also name the model type.
  - `IssueModelNameTests` snapshots the unanchored (never anchored and removed), dependency and frozen-copy messages.

### Fixed

- **A write through a model's original handle, after the model was added to a tested tree, never reached the tester, and the `expect` waiting on it stalled silently.** A handle carries its access from where it was read. A model created outside the tree, e.g. a duplicate built with `init` and then appended, keeps an access-less handle, yet writes through it change the live model. `TestAccess` never saw them: its recorded state kept the old value, so an `expect` on the new value read true but failed its "recorded matches live" check, and no further wake came. The wait then ended at the drive's quiet window (2 s × `SWIFT_MODEL_TIMEOUT_SCALE`; under parallel load, never) as a timeout that reported nothing, because the predicate itself held. Downstream, split-then-duplicate tests in an editor took 20 s alone and hit the 120 s test cap on CI.
  - A write whose handle carries no access now notifies the root's `TestAccess` of the tree it landed in. The fallback is gated on `isTesting`, so production writes are unchanged.
  - An `expect` that times out with its predicates met on live state but the recorded state lagging now fails with `Expectation met on live state, but the tester's recorded state never caught up: Model.property` and the diff, instead of returning as if it passed.
  - `PreAnchorHandleWriteTests` covers writes through the creation handle, from the parent and from a child method. Without the fix, both fail with the new message. `LaggingRecordedStateTimeoutTests` covers the report.

---

## [1.1.3] — `settle()` no longer spins while a task is pending its first run

### Fixed

- **`settle()` could spin forever on a CPU core while a model task was waiting to start, and starve the whole test process.** The drive loop holds its quiet window open while a registered task has not run yet. When that was the only pending work, every wait in the loop returned at once, so the loop re-checked in a tight spin without giving up its thread. A task spawned without the harness executor (for example from a main-queue callback) starts on the cooperative pool. Once enough tests spun at the same time they held every pool thread, so those tasks never started and no settle could finish. The `.modelTesting` trait-cap watchdogs run on the same pool, so they starved too and never cancelled the test. Downstream, one `settle()` pinned about 10 cores for over 23 minutes, most of it in `hasPendingStartTask`'s tree walk.
  - While a task that hasn't started is the only thing keeping the model from idle, the loop now sleeps a 1 ms poll interval on the timer, freeing its thread, instead of re-checking at once.
  - `SettlePendingStartSpinTests` reproduces the deadlock on a single-thread task executor: a pending task needs the thread `settle()` runs on. Before the fix the test hit its 30 s trait cap; after it, it passes in under 0.1 s.

---

## [1.1.2] — Over-aligned storage and element ids no longer crash (wasm `LocalStorage<UInt64>`) + WASM runtime smoke in CI

### Fixed

- **Local, environment and preference storage of an over-aligned value type, and collection elements with an over-aligned `id`, read garbage or crashed.** On wasm32 that is any 8-byte-aligned type: reading a `LocalStorage<UInt64>` trapped with "null function" in `keypath_destroy` under `Context.willAccessStorage`, and `Int64` or `Double` did the same. On 64-bit platforms it takes a 16-byte-aligned type, such as a SIMD vector. The cause is a Swift compiler bug, present in 6.3.3 and 6.4.0: a key path formed in generic code whose subscript index has a layout that depends on a generic parameter is packed and unpacked at different offsets when that index is aligned beyond a pointer. SwiftModel formed such key paths for storage (`[_metadata: ContextStorage<V>]`), preferences (`[_preference: PreferenceStorage<V>]`) and container elements (`[cursor: ContainerCursor<ID, …>]`).
  - Storage and preference paths are now indexed by the storage's non-generic key, and `ContainerCursor` boxes its `id`, so no index layout depends on a user type. The unused generic `Model[_metadata:]` / `Model[_preference:]` subscripts are removed.
  - `OverAlignedKeyPathIndexTests` covers all four paths with `SIMD2<Double>`, so the regular macOS and Linux runs catch a regression. Every one of those tests crashed before the fix.
  - `scripts/wasm-smoke` builds a small executable (`Tests/WASMSmoke`) for `wasm32-unknown-wasip1` and runs it under wasmtime, covering the 8-byte-aligned wasm32 cases. Before the fix it trapped with the downstream stack. CI's WASM job now runs it, so WASM is executed in CI rather than only compiled.

---

## [1.1.1] — Memoize no longer re-evaluates on torn-down models + `forEach(cancelPrevious:)` cancellation fix

### Fixed

- **A memoize re-evaluated during its model's teardown ran its producer on the torn-down model, recording unattributed "memoize(...) on an unanchored model node" issues.** A teardown cuts a model's parent links before it destructs the model and cancels its memoizes, and the parent-link change wakes memoizes that read ancestors. On the `withObservationTracking` path the re-evaluation is scheduled on the background queue; one already past its cancellation check blocked on the context lock until the cascade finished, then ran `produce()` on a model with no ancestors. A producer like `node.memoize { node.member(in: .ancestors) ?? DocumentModel() }` then fell back to a fresh, never-anchored model, and the memoize it called on that model reported. The report was raised on the background queue after the test had finished, so it was attributed to no test and made `xcodebuild` exit nonzero despite `TEST SUCCEEDED` (57 per run of a downstream app's editor tests).
  - Once inside the context lock, the memoize's update closure now checks whether the model has been destructed, and if so serves its last produced value instead of running the producer. The result would have been discarded anyway, because teardown clears the cache.
  - `MemoizeDuringTeardownTests` reproduces the downstream shape. Without the fix, 200 iterations ran the producer on a torn-down model 293 times and recorded 186 unattributed issues; with it, zero and zero.

- **Cancelling a `forEach(cancelPrevious: true)` subscription could leave its in-flight body running.** A child task is spawned first and keyed into its parent's cancellation context afterwards (`inheritCancellationContext()`), so the parent's context could be cancelled in between. Its cancel had then already run and never reached the child. For `forEach(cancelPrevious:)` that meant `subscription.cancel()`, landing right after a body started, cancelled the outer loop but left the body running to completion. The same hole applied to any `task { … }.inheritCancellationContext()` inside a task whose context was just cancelled. `InheritCancellationContextTests.testForEachCancelPreviousInheritsContext` hit it intermittently in CI and 7 times in 10 when run alone locally.
  - One-shot contexts — the anonymous `cancellationContext { }`, which every `node.task` is wrapped in — now use a `ContextToken` key that stays cancelled once cancelled.
  - Closing the token and taking the snapshot of its registrations happen in one critical section under the store's lock. Keying a cancellable into a closed context (or registering one inside it) takes the same lock and cancels it at once. So a registration racing the cancel either lands in the snapshot or sees the context closed, never neither.
  - User keys (`cancellationContext(for: key)`, `cancel(for:)`, `cancelInFlight`) stay reusable: they are not one-shot.
  - Validation: with the race window artificially widened, the test failed every run before the fix and passes every run after it. Alone it went from 3/10 passing to 20/20. `CancelledContextKeyingTests` pins the behaviour deterministically; its public-API case fails without the fix.

---

## [1.1.0] — Signals (`onSignal` / `signal` / `onTeardown`) + `TestPredicate` `==` no longer leaks into app code

### Added

- **Signals: `onSignal` / `signal` / `onTeardown` — async work on request, and work that outlives its model.** `onCancel` runs synchronously during teardown, so it can't `await`. And a `Task` started from it is invisible to tests (and starves under parallel test load), while `node.task` can no longer start there — the whole removed subtree is already sealed. Apps ended up with raw `Task.detached` fallbacks and hand-built shutdown registries.
  - `node.onSignal(key, once:cancelPrevious:) { cause in … }` registers an async handler. `await node.signal(key, to:)` reaches handlers like `send(_:to:)` reaches event listeners (default: the model and its descendants; `.ancestors` and `.dependencies` work too), runs them concurrently, and returns when they have finished. Signals are repeatable.
  - Every handler also gets one final call when its model is removed, with `SignalCause.removed`, versus `.requested` for a signal. The final call runs after the model is gone, so handlers capture what they need.
  - `node.onTeardown { … }` is the removal-only form, for things like fading out audio after a player's model is removed.
  - Runs of one handler never overlap (`cancelPrevious` cancels the running one first). `once` runs a handler at most once in total. Cancelling the returned `Cancellable` unregisters the handler. Cancelling the caller of `signal` cancels the runs it started.
  - Runs are never hosted by their own model: in production they are plain tasks, and under `.modelTesting` they run on the test's executor. `settle()` waits for them. A run the test caused that is still going at the end is reported as an active task. Removals caused by the harness's own end-of-test teardown run after the exhaustivity check (unchecked), and the scope waits for them, cancelling what is still parked, before it returns.
  - Handlers live in each model's existing task registry, and `signal` reaches them through the same `reduceHierarchy` routing events use, so there's no new traversal. `SignalTests` and `TeardownWorkTests` cover reach, keys, repeatability, `once`, unregistering, serialization, cancellation, a fade stepping on a frozen `TestClock` after removal, whole-tree release outside the harness, and the end-of-test semantics.

### Fixed

- **A user `onCancel` handler that started new work during a sealed model's teardown drain was silently dropped.** `AnyContext.onRemoval` seals a model's `Cancellations` store, then drains it synchronously via `cancelAll()`/`cancelAll(for:)`. If one of the drained `onCancel` closures itself called `node.task { }`, a nested `node.onCancel { }`, or `forEach`, that registration landed on the already-sealed store: `Cancellations.register` cancelled it immediately before its body ever ran, with no signal — indistinguishable from the expected-silent case of a registration racing teardown from a different thread. `Cancellations.register` now checks a thread-local, `threadLocals.isDrainingCancellations`, set only around the synchronous drain in `cancelAll()`/`cancelAll(for:)`, and calls `reportIssue` (outside the lock) when a same-thread registration lands on a store sealed by the drain it's running inside of. A cross-thread race against teardown still stays silent, as intended — including a `Task { }` spawned from an `onCancel` handler that registers later: a thread-local, unlike a `@TaskLocal`, isn't inherited by that task. `OnCancelDuringTeardownRegistrationTests` is the regression coverage.

- **SwiftModel's `==` overloads that return `TestPredicate` no longer hijack plain comparisons in app code.** The two public `==` operators behind `expect { a == b }` (which let a failure print both sides) were visible to every file that imports SwiftModel, and outside a builder they could win: `let immediate = self.outcome == .needsNewPlayer` in non-test code inferred `TestPredicate` rather than `Bool`, and needed an explicit `: Bool`. Both operators are now `@_disfavoredOverload`, so an untyped comparison infers `Bool` again. Disfavoring them alone would have cost `expect { }` its diffs: the builder's `Bool` `buildExpression` was already disfavored, so each path carried one disfavored declaration and the solver broke the tie toward the concrete `==` (`expect { model.outcome == .needsNewPlayer }` degraded from the `− .needsNewPlayer / + .pending` diff to a bare "Expectation not met"). `AssertBuilder.buildExpression(Bool)` is therefore removed. A plain `Bool` now reaches the existing `buildExpression(Bool?)` through a value-to-optional conversion, and that extra cost keeps the tie going to `TestPredicate`. Builder failure output for optional and enum implicit-member comparisons is byte-identical to before on Swift 6.3 and 6.4. Two new `builder … == …` snapshots in `OutputSnapshotTests` now pin it, where before only an explicitly `TestPredicate`-annotated predicate was covered. Comparisons like `expect { model.count == 99 }`, where a concrete `==` exists, now also show the diff on Swift 6.3, where they previously printed just `count == 3`. On 6.4 they print what they did before. `TestPredicateOverloadTests` (plain `import SwiftModel`) is the regression test for inference outside a builder, and it fails to compile without the fix.

---

## [1.0.21] — Write-lock holder resolves through read probes (AB-BA deadlock fix)

### Fixed

- **A `memoize` first-access evaluated under a read probe deadlocked against any concurrent writer.** Every write path takes the access write lock (A) before the context hierarchy lock (B), resolving the holder from `ModelAccess.active ?? … ?? ModelAccess.current`. But several `ModelAccess` subclasses are not writers at all — they are short-lived *probes* installed with `usingActiveAccess` to observe reads: `RegistrarDetector` (run by **every** `Observed` with the default `coalesceUpdates: true`), `AccessCollector`, `ForceObserver`, the debug/undo/path collectors. Their `acquireWriteLock()` is the inherited no-op, so a probe standing as `active` *terminated* the holder chain at itself: the memoize took no A and then took B — while the nested memoize inside its `produce()`, which runs with `active` deliberately cleared so nested memoizes don't inherit the probe, resolved the chain down to the real `TestAccess` and asked for A with B already held. That B→A against any concurrent `beginDirectWrite`'s A→B is an AB-BA, and it wedged a downstream `xctest` process in roughly 3 of 5 full-module runs (diagnosed from a live `sample`: one thread in `Observed.init`'s detector probe → `memoize` → `context.lock` → nested `memoize` → `TestAccess.acquireWriteLock`, blocked, against another holding A inside `Context.beginDirectWrite` blocked on B, with 41 of 46 threads queued behind them).

  `ModelAccess.writeLockOwner` makes a non-owning access **transparent** to that resolution, so every holder chain resolves *through* probes to the real lock owner. Outer and nested evaluations then land on the same instance, which is what makes the recursive re-entry work — `NSRecursiveLock` re-enters on identity, not on "any `TestAccess`", the same constraint documented at `Context.transaction(writeLockHolder:_:)`. Ownership is declared once at `init` (only `TestAccess` passes `true`), and `WriteLockOrderingTests` is the guard for the inverse mistake: an access that implements `acquireWriteLock` without declaring ownership records an empty log and fails there rather than losing serialization silently. Production is unaffected — with no `TestAccess` in the graph the chain already resolved to `nil` — beyond one branch per non-`nil` term on the write path. `MemoizeProbeLockInversionTests` is the regression test: it deadlocks on iteration 0 of 200 without the fix and completes 200 iterations in ~1.5 s with it.

- **Warning-free build on Swift 6.4 (Xcode 27.0).** Five warnings the 6.4 toolchain introduced, none on 6.3: `withExpectedIssue` is deprecated in `swift-issue-reporting` 2.x (the `IssueReporting` identity the manifest selects on 6.4+) — the one library-code site, `TestAccess`'s soft "skipped assertion" failure, now calls `_withKnownIssue` behind `#if compiler(>=6.4)`, the drop-in the deprecation names for exactly that use and, in 2.1.0, literally what `withExpectedIssue` forwarded to (xctest-dynamic-overlay 1.x, the < 6.4 identity, keeps `withExpectedIssue`); a `ModelScope` snapshot test is now `@MainActor` (its `init` and `body` are main-actor-isolated SwiftUI); an unnecessary `try` on a non-throwing `withKnownIssue` body; a `var` whose only "mutation" is a `nonmutating set`. Full suite green on both toolchains.

  **Two resolutions, not one.** `beginDirectWrite` / `stateTransaction` resolve two different things off a single chain walk, and conflating them is the trap: `activeAccess` — the first access in the chain, probe or not — is the one `finishWrite` notifies via `didModify`, which is how `ViewAccess` (SwiftUI's re-render signal), `AccessCollector` and `LastSeenAccess` learn about a write; `writeLockHolder` is the one whose write lock is taken before the hierarchy lock, and only that one skips non-owning accesses. An intermediate version of this fix used one value for both and silently stopped notifying every non-owning access — a SwiftUI view would have stopped updating on the non-registrar path — and neither the full suite nor any of the seven CI jobs caught it; it was found by re-running CI on `main` before tagging, via a 2-in-20 serial flake in `testForEachCancelPreviousInheritsContext`. `WriteLockOrderingTests.writeNotifiesANonLockOwningAccess` pins it.
---

## [1.0.20] — Xcode 27 consumer fixes: one `IssueReporting` identity per toolchain + declared `ConcurrencyExtras` dependency

### Fixed

- **Consumers building with Xcode 27 / Swift 6.4 no longer get two `IssueReporting` package identities, and `SwiftModel` links as a standalone dynamic framework.** Two manifest-only changes, both surfaced by a downstream app's Xcode 27 CI (`Multiple commands produce '…/IssueReporting_…_PackageProduct.framework'` ×18, and `Undefined symbols … ConcurrencyExtras.AnyHashableSendable … referenced from SwiftModel.o` at the `SwiftModel` framework link):

  - *IssueReporting identity.* pointfreeco split `xctest-dynamic-overlay` into `swift-issue-reporting` (2.x, the real module) and kept `xctest-dynamic-overlay` 1.13 as a shim whose 6.4 manifest re-exports a product also named `IssueReporting`. Their libraries pick the URL by tools version (SE-0152 versioned manifests): < 6.4 → `xctest-dynamic-overlay`, 6.4+ → `swift-issue-reporting`. swift-model's unconditional `xctest-dynamic-overlay` declaration therefore kept a second identity in every 6.4 consumer's graph; SwiftPM tolerates that for static linking, but Xcode names dynamic package-product frameworks after the *product*, so both packages produced the same framework. The manifest now mirrors pointfree's own with a `#if compiler(>=6.4)` switch (`swift-issue-reporting` from 2.1.0, the first tag of the split-out repo; `xctest-dynamic-overlay` from 1.11.0 as before, the `OMIT_DYNAMIC_TEST_SUPPORT` floor the WASM job relies on — 2.1.0 carries the same lever). Toolchains < 6.4 (CI's Linux/Android/WASM lanes, Xcode 26) resolve exactly as before; on 6.4 the graph carries `swift-issue-reporting` only.
  - *Undeclared `ConcurrencyExtras` import.* `SwiftModel` imports `ConcurrencyExtras` (`Internal/TestExpect.swift`) but only reached it transitively through swift-dependencies. Xcode 27 builds each package product a dynamic consumer depends on as its own dynamic framework and links a product only against what its target declares, so the transitive reach became a link failure. `swift-concurrency-extras` is now declared on the `SwiftModel` target. It was already in the graph via swift-dependencies, so nothing new is fetched.

  Verified with the full suite on both Xcode 26 (6.3.3 → `xctest-dynamic-overlay` 1.13.1) and Xcode 27 (6.4 → `swift-issue-reporting` 2.1.0), and by a downstream app's schemes building on Xcode 27 against the patched package.

  **Upgrade note for Xcode 27 / Swift 6.4 consumers.** The switch only removes the second identity if *every* declarer in your graph has moved. Older releases of other pointfree packages declare `xctest-dynamic-overlay` unconditionally — `swift-clocks` < 1.1.1, `swift-custom-dump` < 1.7.3, `swift-snapshot-testing` < 1.19.4 are the ones we hit — and a `Package.resolved` that still pins one of those fails on 6.4 with *"multiple packages ('swift-issue-reporting', 'xctest-dynamic-overlay') declare products with a conflicting name: 'IssueReportingTestSupport'"*. `swift package update` did **not** move those pins in our checkout; deleting `Package.resolved` (and `.build`, or Xcode's package cache via *File ▸ Packages ▸ Reset Package Caches*) and resolving fresh did. Check with `grep xctest-dynamic-overlay Package.resolved` — on 6.4 it should not be there.

### Tests

- **The test suite compiles on Swift 6.4 (Xcode 27.0).** 6.4's region-isolation checker rejects two `withTaskCancellationHandler` call sites in `CancellationTests` and `InheritCancellationContextTests` ("passing closure as a `sending` parameter risks causing data races"): the `onCancel` closure implicitly captured a `LockIsolated` counter that the enclosing `model.task { }` closure also uses, and the checker merges the two closures' regions. An explicit `[$count]` / `[$cancelCount]` capture list gives `onCancel` its own copy of the (Sendable) reference and the checker is satisfied. No behavioural change; the library itself already compiled on 6.4 once 1.0.19 landed.

---

## [1.0.19] — Swift 6.4 `@Model` closure-property compiler crash fix

### Fixed

- **`@Model` no longer crashes the Swift 6.4 (Xcode 27.0) compiler for closure-typed properties.** 1.0.0 gave function-typed `@Model` properties a plain `get` read accessor instead of a `_read` coroutine to work around a swift-frontend 6.3 IRGen crash (`ScalarPairTypeInfo<FuncTypeInfo,…>::loadAsTake`) when the closure's signature carries a struct passed indirectly — more than four fields — in `-Onone` builds. That carve-out was gated on `#if !compiler(>=6.4)` on the assumption the bug would be fixed in 6.4. It was not: Swift 6.4 SIGSEGVs with the same signature on `@Model struct M { var make: @Sendable (String) -> SixFieldStruct }`, so any debug build of a client with such a property failed to compile on Xcode 27. The gate is removed; the `get` now applies on every compiler version. Observation is unchanged (the `get` calls the same `_$modelSource[read:]` subscript), and the write path (`_modify`, which yields an address rather than a value) never had the problem.

---

## [1.0.18] — Cross-tree model-dependency deadlock fix

### Fixed

- **A model dependency shared across model trees could deadlock the process.** `AnyContext.dependency(for:)` resolves a model dependency while holding its own tree's hierarchy lock, and the resolution copied the dependency model through `MakeInitialDependencyCopyTransformer` → `Model.shallowCopy` → `ModelContext.makeFrozen`, which reads the model's state under **that model's** hierarchy lock. A dependency declared as a `static let` is shared, so the model being copied is routinely anchored in a *different* tree: two threads resolving two such dependencies in opposite order took the two locks in opposite order and deadlocked. Every other thread that then wanted either lock — in a `.modelTesting` run, including the executor the wait verbs drain — queued behind them, so a two-thread deadlock became a whole-process hang in which every `expect` rode to its ceiling and reported a timeout. It was diagnosed from a live `sample` of a hung CI run showing four threads in `__psynch_mutexwait` with none holding-and-running, which is what an AB-BA looks like; it reproduced at roughly 3% of full test-plan runs on 1.0.16 and 1.0.17 alike, and neither the drain queue's QoS nor the number of cores affected it.

  The transformer now resolves genesis state *before* copying rather than after, which removes the foreign-lock acquisition entirely — and the frozen state it used to take that lock for was never used on this path. `Reference.setContext` captures genesis on the very first anchor, so every Reference that has (or ever had) a live context has genesis, which is exactly the case in which `shallowCopy` would freeze under a foreign lock; and `!_hasGenesis` implies the Reference was never anchored, so it has no context and no lock to take. The retained fallback is therefore foreign-lock-free by construction. The one observable side effect of the skipped `shallowCopy` — clearing `modelContext.access` when it freezes an anchored model — is preserved under the identical condition. `DependencyLockInversionTests` is the regression test: two trees, two `@Model`-typed `static let` dependencies resolved concurrently in opposite order, with a progress-based verdict rather than a wall-clock one so a slow machine cannot fail it.

---

## [1.0.17] — Hot-path performance: index-keyed accessors, lock-free registrar lookups, 10× faster collection reconcile

### Added

- **Contention / scaling probe in `SwiftModelBenchmarks`** (`--contention`, `--profile "<row>" <threads>`). Reports ns per op *per thread* at 1/2/4/8 threads for reads and writes on distinct trees, on distinct children of one tree, and on one shared model, next to raw lock primitives, shared-object refcount traffic and an actor baseline. It is the measurement behind the read/write-path performance work that follows: on an M1 Max, independent trees on 8 threads read 10× slower per thread than on one (process-global key-path retain/release, the observer-KP stripe lock, a coroutine-frame malloc and a weak load per read), and writes to different children of one tree serialise on the hierarchy lock at ~7× per write on 4 threads. Runs off the main thread so the MainActor can drain the main-registrar queue as it would in an app.

- **A stable per-property index on every `@Model`'s `_State` — framework-facing groundwork, not API.** The macro now emits `_trackedPropertyCount` and `_trackedPropertyKeyPaths` on the generated `_State` struct: a zero-based index per tracked property in declaration order, covering exactly the fields of `_State` and nothing else (`let` properties, `@ModelDependency`, `@_ModelIgnored` and computed properties have no index, as they have no field). `_ModelStateType` gains all three as requirements, plus `_trackedPropertyIndex(of:)` to map a `_State` key path back to its index; `_EmptyModelState` and non-macro conformers report `0` / `[]` / `nil`. Nothing in the library reads the table yet and no accessor, `_ModelSourceBox` or `Context` code path changed. It is the table the follow-up read/write-path work keys on: today every tracked access passes a `\_State.prop` literal, whose `_swift_getKeyPath` retains one process-wide object from every core (the 8-thread cliff the contention probe measures), and both the observer-KP cache and `modifyCallbacks` hash that object — a per-context table indexed by a small integer the accessor passes as a literal removes all three. The members are computed rather than `static let`s because `PartialKeyPath` is not `Sendable` and Swift forbids static stored properties in generic types (a generic `@Model`, or one nested in a generic type, makes `_State` generic), so `_trackedPropertyIndex(of:)` is an identity-then-structural scan of the key-path array — a registration-time cost only, never per access. Under `defaultIsolation: MainActor` the members inherit `_State`'s `nonisolated`.

### Changed

- **A write to a collection of `@Model` children costs ~0.25 µs per existing element instead of ~2.3 µs, and appending or removing one element ~0.2 µs per existing element instead of ~3.5 µs — the per-element constant of collection reconcile, which sets the length of the longest hierarchy-lock holds in an app.** Every write to an `IdentifiedArrayOf<Child>` / `[Child]` / `IdentifiedArrayOf<@ModelContainer enum>` property — including `items[id: x]?.value = …`, whose element write goes to the child's context and then writes the unchanged collection back — reconciles the new value against the registered child contexts under the tree's hierarchy lock. On an M1 Max in Release, a 500-element `IdentifiedArray` written back with the same ids cost 1.15 ms and one append + remove pair 3.55 ms (profile attribution below); they are now 126 µs and 208 µs. Nothing about what a write *does* changed: same-id elements keep their live context, a different id at the same index is a replacement (old torn down, new activated, in that order), removed children are torn down before the new ones activate, `onActivate` runs after the lock is released, same-id write-backs notify nobody, duplicate ids are conflated (and diagnosed in DEBUG) as before. `CollectionReconcileFastPathTests` pins each of those, and passes unchanged against the previous implementation. Where the time went, per element, every write:

  - *Activating everything after a structural change.* An append ran `element.activate()` over **all** N elements — a `ModelTransformerVisitor` walk of each element's value tree that instantiated a cursor key path (`_swift_getKeyPath`, resolving generic metadata by mangled name) and composed a `_modelState` key path per property, to reach a context whose `onActivate()` then returned `false` because it was already active. Half of an append. `updateContextForCollection` now returns the elements it actually registered and `_performCollectionSet` activates exactly those. That is sound because every path that creates a context activates it before its write returns (the single-child write, the collection write, `materializeLazyContext`, the anchor) and `Context.onActivate` recurses through registered children, so an element that took the fast path cannot hold an unactivated context; the `T: Model` single-child write already worked this way.
  - *Two `collectionIsSame` walks boxing every element as `Any`.* The id-sequence check ran once inside the transaction and once as `stateTransaction`'s `isSame`, each a `zip` over both collections with an `as? any Model` existential cast, an `as!` and a witness-table `.id` per element. The positional `.id` comparison is now made once, inside the reconcile pass, and `isSame` reads its result.
  - *`ModelRef` hashing and a set-subtraction diff.* Removal detection built `Set(prevChildren.keys)`, inserted every element's `ModelRef` into a second set, and subtracted — three `AnyHashable`-plus-key-path hashes per element (`AnyKeyPath.hashValue` walks the path's component buffer each time), plus one more hash and an `AnyHashable ==` (a dynamic cast for integer ids) for the `children[containerPath]?[modelRef] === existing` registration check, plus a hash of the container key path itself per element. `ModelRef` now caches its key-path hash; "seen" is a `Set<ObjectIdentifier>` of Reference identities; the traversal's bucket is resolved once per write; and the registration check no longer hashes at all: each child's `Reference` carries a registration record — its position in the parent's bucket, written at registration and refreshed by `removeChild` for the entries a removal shifts — and the fast path verifies the bucket entry at that position by identity (`AnyContext.referenceIdentity`), which is exact because a context is only ever in a bucket while registered there and a `Reference` has one live context. A stale or foreign record just falls back to the hashed lookup, which refreshes it.
  - *Four lock acquisitions and three weak loads to classify an element.* `lifetime` (Reference lock, weak `_context` load, hierarchy-lock re-entry), `hasLazyContextCreator` (Reference lock), `context` (Reference lock, weak load) and a second `context` for the identity comparison. `Reference.reconcileSnapshot()` is one locked read of the destructed flag, the pending-creator flag, the snapshot lifetime, the hierarchy lock and the registration record — and does not load the weak context at all, so the fast path never retains a `Context` (contexts carry weak references, so every retain/release of one goes through the side table).
  - Smaller: the container-element visitor writes an element back only when it changed it; `removeChild` resolves the child by its own key instead of a linear identity scan and removes in place instead of copying the bucket; the reconcile bookkeeping is `@exclusivity(unchecked)` (lock-protected, never held open) so the per-element dynamic access checks are gone.

  Best of 3, ns per op: section 5 `append+remove item` n=0 / 100 / 500: 39 241 / 728 620 / 3 549 614 → 36 104 / 72 777 / 207 600 (n=500: 17×); section 5b2 (`[Child]`) 35 155 / 730 279 / 3 578 157 → 33 538 / 70 149 / 209 937; section 5b `value-update` 2 899 / 222 869 / 1 148 316 → 1 334 / 26 438 / 125 746 (n=500: 9.1×); section 5c `append+remove path` 43 582 / 1 384 277 / 6 795 793 → 39 614 / 421 011 / 1 957 528 and `value-update` 2 902 / 359 647 / 1 817 116 → 1 372 / 197 865 / 998 593. Section 5c improves least: ~80 % of what remains there is the `@ModelContainer` macro's generated `visit`, which instantiates a case-cursor key path (`path(caseName:value:get:set:)` → `_swift_getKeyPath`) per element before the visitor can decide anything, and the macro is out of this change's scope. Section 1 `wideHierarchy activate+release` n=100 / n=1000: 3 779 496 / 54 780 348 → 3 114 869 / 31 633 225 — the anchor traversal takes the same per-element classification — with `simpleModel` / `parentChild` unchanged (18 432 / 66 504 → 18 604 / 65 628). Section 2 `property read` / `write` 320.5 / 748.3 → 321.1 / 751.6 (same-load baseline; unchanged), `--contention` `c4 write distinct trees` 1T 531 → 515. What is left per element is the unspecialised `IdentifiedArray` element read (a `_read` coroutine whose frame is heap-allocated from generic code) — once for the new element and once for the old-collection id walk — the Reference lock, and the seen-set insert.

- **Writers to different children of one model tree serialise on less: Apple's `ObservationRegistrar` `willSet`/`didSet` now fire after the tree's hierarchy lock is released, not inside it.** Every tracked write held the per-tree `NSRecursiveLock` across the store, `didModify`, the observer-token fetch, *and* both registrar calls — each of which takes the registrar's own `os_unfair_lock`, walks its `Set<AnyKeyPath>` bookkeeping and, for `willSet`, dispatches every one-shot `onChange` synchronously — so writers to unrelated children of the same tree queued behind each other's registrar work. `Context.finishWrite` now captures the `TestAccess` / collector callback and builds the post-lock callbacks under the lock as before, then unlocks, then fetches the observer token (under the Reference's leaf lock alone — the read side's order) and fires the registrar. What an observer sees is unchanged: the value was already written back before the registrar fired under the old code too, so a registration made before the store is still notified and one made after it has already read the new value; no update can be lost. Same-value writes still notify nobody (`isSame` is decided under the lock, and `finishWrite` is not entered for them); on the main thread the strict `willSet → drain → didSet` sequence for both registrars is preserved verbatim; off main, the main registrar is still bundled through `MainCallQueue.notifyRegistrar` after the store; the relative order registrar → access callback → post-lock callbacks and the `lockHeldBackgroundCalls` deferral are the same; the batched (`_withBatchedUpdates`) path is untouched. The only new interleaving is a reader on another thread that projects the new value between the unlock and `willSet` and is then notified of a change it has already read — a spurious wake, benign under one-shot semantics. Two supporting details: whether the tree has a main registrar is now a `Bool` (`RegistrarPair.hasMain`, published by the same locked write as `_main`) rather than an `Optional<ObservationRegistrar>` — even `!= nil` on that resilient enum is an unspecialised generic call that copies and destroys the value through its witness table, a quarter of an observer-less write when it sat on the path — and the registrar is then read lock-free after the unlock, which is sound because `_main` is write-once and was observed non-nil under the lock. A new test (`DualRegistrarTests.testConcurrentSameValueWritesAreSilentAndRealChangeFiresOnce`) pins that a storm of concurrent same-value writes reaches no one-shot observer and the first real change fires it exactly once.

  Measured on an M1 Max in Release (`--contention`, ns per op per thread at 1 / 2 / 4 / 8 threads, best of 3, baseline and after interleaved, with another workload on the machine): `c4 write children of ONE tree` 569 / 1724 / 4145 / 11731 → 530 / 619 / 2901 / 8098, `c4 write ONE shared model` 557 / 963 / 3059 / 14058 → 514 / 973 / 4091 / 10393 (eight writers to one *property* now hand off two locks in sequence instead of one, which costs at four threads and pays at eight), `c4 write distinct trees` 560 / 629 / 883 / 1308 → 517 / 545 / 623 / 1139, `c4m write children of ONE tree, main-tracked` 1351 / 4489 / 14259 / 38487 → 1968 / 3748 / 9282 / 25589 (the 1T baseline is an outlier — its other runs were 2350 and 1853), `c4m write ONE shared model, main-tracked` 1820 / 4183 / 13250 / 37088 → 2034 / 3850 / 8199 / 19383, `c4m burst 100k writes ONE model, main-tracked` 1932 / 4462 / 14033 / 37592 → 1966 / 3540 / 8004 / 19382, `c4m write distinct trees, main-tracked` 1981 / 1318 / 2184 / 2351 → 1819 / 1651 / 2006 / 2935 (noise), `c5 1 writer + N-1 tracked readers ONE tree` 557 / 1379 / 1991 / 5241 → 523 / 895 / 1970 / 4564, `c5 … distinct` 559 / 565 / 578 / 711 → 517 / 526 / 565 / 734. Section 2 `property read` 327 → 317 ns and `property write` 754 → 740 ns (both within noise); every section 5 hierarchy-mutation row is within ±3 %. Section 3 `property write (onChange observer)` reads 3.3 → 7.2 µs, and that number has changed meaning: its `onChange` reaction runs on the cooperative pool and contends with the writing loop for the same tree lock, and with the registrar inside the lock the reaction task was starved — it reacted to 3 740 of the 100 000 writes, the rest coalescing while it waited. It now reacts to ~57 000 of them, and each reaction is a tracked read, a write and a fresh one-shot registration that the next write has to dispatch to. The benchmark now prints `reactions delivered: N of 100000 writes` under that row so the two are read together.

- **A tracked `@Model` property read is now ~380 ns instead of ~730 ns on the main thread, and an untracked one ~135 ns instead of ~220 ns (M1 Max, Release), from four fixed costs the read path paid on every access.** First, the read was a `_read` coroutine nested inside another (`_ModelSourceBox.subscript(read:access:)` yielding straight out of `Context.subscript(statePath:observeCallback:)`), and the combined yield-once frame did not fit the caller's coroutine buffer, so every anchored read heap-allocated it (`swift_coroFrameAlloc`, a malloc/free pair). Both are plain getters now: the Context-level read (`Context.readLocked`) always materialised the projection into a local before yielding — that is the exclusivity discipline, and it is kept — so returning it by value is the same copy without the frame. Second, `withUntrackedModelReads` reads resolved the live `Context` through the Reference's weak `_context` (`swift_weakLoadStrong` plus the strong retain/release it hands back, ~15% of an untracked read in the 8-thread profile) only to take its lock; `Reference.readUntracked` now takes the hierarchy lock the Reference already holds strongly and never loads the context. The tracked path still needs the Context object (registrar, observer-KP identity, `activeAccess.willAccess`) and still loads it once — `_context` stays `weak`, because an `unowned(unsafe)` pointer can be loaded after the refcount hit zero but before `Context.deinit` clears the field, and an unlocked weak load racing `setContext`/`clearStateForGeneration` is not something the runtime promises to be safe. Third, a tracked read on the main thread re-took the hierarchy lock a second time to fetch the lazily-created main `ObservationRegistrar`, and paid an `as!` on the registrar box each time; the main/background choice now lives in one accessor (`currentThreadObservationRegistrar`), which makes the main thread the only writer of `_main` by construction — so its own read of it needs no lock (there is no second thread for a data race to involve; off-main readers still lock) — and the cast is an `unsafeDowncast` of a `let` that is only ever assigned a `RegistrarBox`. Fourth, `threadLocals` (a `pthread_getspecific` plus an `Unmanaged` retain/release) was fetched up to six times per tracked read and each flag behind it paid a dynamic exclusivity check; it is resolved once and passed down, and the read-path fields of `ThreadLocals`, `Reference` and `AnyContext` are `@exclusivity(unchecked)` with the invariant that makes that sound written at each declaration (thread-confined or lock-protected, and never held open by a `_modify`).

  Best of 3, ns per op: section 2 `property read` 726 → 380; section 2b `tracked read (no listener)` 727 → 382, `tracked read (inside withObservationTracking)` 871 → 514, `untracked read (inside scope)` 220 → 134, `withUntrackedModelReads { single read }` 229 → 139; section 2c `tracked scan` (120 children × 2 properties) 183.0 → 99.3 μs, `untracked scan` 58.3 → 38.5 μs, `tracked scan (inside withObservationTracking)` 331 → 237 μs, `value-snapshot scan` unchanged (1.56 → 1.51 μs); the in-module probe 679 → 344 tracked and 214 → 94 untracked. `--contention`, ns per op per thread at 1T/2T/4T/8T: `tracked read distinct trees` 473/545/1311/3375 → 345/430/1037/4156, `untracked read distinct trees` 217/226/598/1889 → 136/155/597/2125, `tracked read children of ONE tree` 494/591/2106/6990 → 346/432/1656/4621. The 8-thread distinct-tree rows did not improve and the tracked one is worse: with less local work per read, eight threads hit the two process-global key-path objects (the `\_State.count` literal `_swift_getKeyPath` hands out, and the `_stateObserverKP` cache entry) at a higher rate, and contended refcounting on a shared cache line grows superlinearly with that rate — the 8T profile shows malloc/free, the weak load's retain, `threadLocals.getter` and `swift_beginAccess` gone from the top of stack and `swift_retain`/`swift_release` under `_swift_getKeyPath` / `_stateObserverKP` up in their place. Those two objects are the macro-index follow-up's to remove; nothing in this change touches them. What a reader notices: every O(N) traversal that reads model properties runs close to twice as fast, in the app (SwiftUI `body`, reconciliation walks) and in tests; behaviour is unchanged — observation registration, `withUntrackedModelReads` (still lock-protected, still unobserved), destructed / last-seen reads, the transitions-mode override, memoize/`Observed` dependency collection and `TestAccess` all see exactly the same calls in the same order.

- **A property write costs about half of what it did, and eight threads writing to eight independent models now scale instead of serialising on process-wide state.** A tracked `@Model` property write with no observers measured 1.6 µs on the main thread (1.2 µs off it) on an M1 Max in Release; it is now 0.9 µs (0.68 µs off main). On the contention probe, `c4 write distinct trees` went from 1232 / 1523 / 3065 / 7923 ns per write per thread at 1 / 2 / 4 / 8 threads to 679 / 737 / 784 / 3101 — flat to four threads where it used to be 2.5× worse, and 2.6× better at eight — and `c5 1 writer + N-1 tracked readers distinct` from 1240 / 1378 / 1893 / 3933 to 684 / 719 / 801 / 3487. A write with an `onChange` observer dropped from 4.7 µs to 3.0 µs, and every hierarchy-mutation row (section 5) improved 3–9 % as a side effect. Nothing about what a write *does* changed — the same registrar `willSet`/`didSet` sequence, the same `isSame` short-circuit, the same post-lock callback order and `lockHeldBackgroundCalls` deferral — only what it costs. Where the time went, per write:

  - *Hashing a key path to discover there was nothing to find.* The no-observer fast path in `buildPostLockCallbacks` began with `modifyCallbacks[path] != nil`, which on an empty store ran the `_read` accessor's `?? [:]` — a `Dictionary.init(dictionaryLiteral:)` in unspecialised generic code that instantiates the `(key:value:)` tuple metadata through the runtime's locked cache — then copied the dictionary, fetched the `Hashable` witness for `PartialKeyPath<M._ModelState>` and hashed the key path structurally. The context now keeps a `Bool` beside the store (`hasModifyCallbacks`, maintained by the store's only mutation route); the hash happens only once some `onModify` is actually registered.
  - *Two coroutine frames and a closure box.* A tracked write was a `_modify` in `_ModelSourceBox` yielding into a second `_modify` on `Context`. Each generic `_modify` allocates its frame on the heap (`swift_coroFrameAlloc` — a malloc and a free per frame; on the current allocator the free alone includes a `mach_absolute_time` call), and the sameness check crossed that coroutine boundary as an `((T, T) -> Bool)?` — implicitly escaping, so the `Equatable` overload's `==` thunk was a `swift_allocObject` per write. `Context` now exposes `beginDirectWrite` / `endDirectWrite` / `closeDirectWrite` and the caller yields its own local: one coroutine, one frame, `==` applied directly. Whole-value assignment (`isLoading = true`) gets a plain function, `setValue`, with no coroutine at all. Tuple (parameter-pack) properties keep the two-coroutine shape, because Swift 6.3's SILGen crashes lowering the caller-owned form for a `(repeat each T)` value.
  - *Dynamic exclusivity bookkeeping on thread-confined and lock-protected state.* Every access to a class stored property goes through `swift_beginAccess`/`swift_endAccess` — a per-thread access-set lookup and insert, ~25 ns — and a write touched about a dozen of them across `ThreadLocals` and the context's counters. Those properties are now `@exclusivity(unchecked)`: the check only ever catches an overlapping access on the *same* thread, and none of these has an accessor that yields into user code while an access is open, so there is nothing for it to catch.
  - *Process-wide refcount traffic.* Opening the `lockHeldBackgroundCalls` scope stored an empty array into a thread-local and cleared it again — a retain/release pair on the process-wide empty-array singleton, one cache line every writing thread contends on. The scope is now a `Bool`; the array is created on first deferral. The registrar box was reached through `as?` (a `swift_dynamicCastClass` plus a retain/release of the box) up to four times per write, and the main registrar through a redundant re-entry of the hierarchy lock the write already held; both are now a borrowed read.
  - *Metadata resolved twice, task-locals read twice.* `didSet` lived in a `defer` — a separate function that re-resolved the `_StateObserver<M._ModelState>: Observable` witness table; the same sequence is now written out inline. The `& Sendable` view of the key path (an existential metadata lookup, plus an `Optional` copy of it) is formed only when a `TestAccess` or collector is there to receive it. `ModelAccess.active` / `ModelAccess.current` and the `threadLocals` slot are read once per write and carried down (`finishWrite`, `invokeDidModifyDirect`, `buildPostLockCallbacks`).

  What is left in a write, in order: Apple's registrar `willSet`/`didSet` (its own lock and `Set<AnyKeyPath>` bookkeeping), the one remaining coroutine frame, the `_stateObserverKP` stripe lock — the dominant cost at eight threads, and the subject of the next PR — the `Reference.context` weak load, and the generic metadata for the registrar's subject type.

- **Off-main writes to a main-tracked model now queue one main-registrar notification per (context, property) between main-actor drains, instead of one closure per write.** Every model a SwiftUI view has rendered has a *main* `ObservationRegistrar`, and each write to it from another thread must hand that registrar's `willSet`/`didSet` to `MainCallQueue` for delivery on the main actor. That used to be a closure allocation, a lock and an array append per write — and while the main thread was busy (layout, a long body, a synchronous load) the array simply grew, with `_ArrayBuffer._consumeAndCreateNew` copying it on every append. `MainCallQueue.notifyRegistrar` now keeps a pending set keyed by context identity and observer-key-path identity (the key paths are cached per property, so identity is stable), drops repeats at enqueue time with no allocation, and delivers the distinct pairs in first-insertion order at the point the first of them was queued relative to any other closures. The queue is bounded by the number of distinct properties written between drains, not by the number of writes. Collapsing repeats is safe because Apple's observation is one-shot per registration, and every coalesced write is already applied before its pair is queued, so a registration made after the first delivery has already read the state of all of them — the reasoning is written up at `notifyRegistrar`. Measured in Release on an M1 Max with the new `SwiftModelBenchmarks --burst` probe (100 k off-main writes to one main-tracked property): with the main thread blocked for the burst, **337 µs per write → 1.44 µs** (33.7 s → 144 ms), queue depth 100 k → 1; with main draining concurrently, ~3.5 µs → ~3.2 µs per write. Batched writes (`_withBatchedUpdates`) go through the same path.

  `drainIfOnMain()` — which every main-thread write calls to flush notifications bridged over from other threads — now checks a lock-free flag (`Synchronization.Atomic` on macOS 15 / iOS 18+, a locked `Bool` on older runtimes) and returns without touching the queue's lock or asking for the current thread when nothing is queued, which is nearly always. That was ~10 % of a single-threaded write in the profile; the section-2 `property write` row went from 1600 to 1494 ns best-of-3.

  Two probe corrections that turned up on the way: the `--contention` / `--profile` modes used `dispatchMain()`, which parks the real main thread and hands the main queue to a dispatch worker on which `Thread.isMainThread` is false — so no model in those probes ever had a main registrar and the off-main enqueue path was never exercised by them; they now drive the main queue from the main thread's run loop. And new `c4m … main-tracked` rows measure writes to models that do have one: those cost ~3.1 µs per write on one thread against ~1.25 µs untracked, and scale to ~50 µs at 8 threads on one tree, because the writer and the main-thread drain contend for the queue lock and the tree lock — the enqueue itself is now a small part of that, and the remainder is a separate piece of work.

- **Eight threads reading eight independent models now cost what one thread does, and a tracked read / write no longer touches any process-global object.** On the contention probe (M1 Max, Release, ns per op per thread at 1 / 2 / 4 / 8 threads, best of 3), `c3 tracked read distinct trees` went from 334 / 366 / 898 / 7735 to 277 / 297 / 326 / 520 — flat where it used to be 23× worse at eight threads — `c3 untracked read distinct trees` from 130 / 135 / 238 / 2200 to 105 / 109 / 112 / 112, `c4 write distinct trees` from 631 / 697 / 764 / 3944 to 550 / 594 / 622 / 1054, and `c5 1 writer + N-1 tracked readers distinct` from 633 / 654 / 822 / 6354 to 552 / 559 / 571 / 807. The single-thread rows improved too: section 2 `property read` 377 → 318 ns and `property write` 901 → 819 ns; section 2b `tracked read (no listener)` 373 → 320, `tracked read (inside withObservationTracking)` 503 → 448, `untracked read (inside scope)` 132 → 106, `withUntrackedModelReads { single read }` 138 → 111; section 2c `tracked scan` (120 children × 2 properties) 96.9 → 84.2 μs, `untracked scan` 37.5 → 30.4 μs, `tracked scan (inside withObservationTracking)` 230 → 209 μs (`value-snapshot scan` unchanged at 1.48 μs); section 2d `8-thread tracked read (distinct models)` 7300 → 610 ns; the in-module probe 335 → 283 tracked and 92 → 65 untracked. Section 3 (`property write (onChange observer)` 2996 → 2798 ns), section 1 (activation) and every section 5 hierarchy-mutation row are unchanged within noise. The one shared-lock row, `c3 tracked read children of ONE tree`, is 331 / 375 / 855 / 4254 → 285 / 330 / 906 / 3795: those readers serialise on the tree's hierarchy lock, which this change does not touch.

  Two process-wide objects were left on the read and write paths after the previous two changes, and eight cores retaining one object is what turned a 350 ns read into a 7 μs one. The first was the `\_State.prop` key-path literal itself: each accessor evaluated it (`_swift_getKeyPath` hands back one interned object per literal, at +1) on every access, and `_ModelSourceBox` / `Context` then hashed and retained it further to find the property's observer token and `onModify` callbacks. The second was that observer-token cache — a process-wide, 16-stripe dictionary keyed by `(context, key-path object)` whose stripe lock and retained entry every tracked read and write in the process went through. Both are gone:

  - *The accessor passes the property's index, not a key path.* The `@Model` macro now emits `_$modelSource[read: 3, access: _$modelAccess, get: { $0.count }, path: \_State.count]` and the matching `[write: 3, …, get: { $0.count }, set: { $0.count = $1 }, path: \_State.count]` — the tracked index PR #62 put on `_State` (`_trackedPropertyKeyPaths[3]` is `\_State.count`), the projection and write-back as capture-free non-escaping closures (a function pointer and a null context), and the key path as an `@autoclosure` that only key-path-keyed consumers evaluate: the construction frame inside a user-written `init`, a `TestAccess` / `ViewAccess` / debug collector, undo, and the `withObservationTracking` gap shadow. The anchored hot path never forms it — no `_swift_getKeyPath`, no `swift_getAtKeyPath`, no key-path hash. `ModelAccess.willAccess` / `didModify` take the key path the same way, so the bare anchor-holder access every `withAnchor()` model carries (whose implementations are no-ops) never forms it either; that one was the last 8-thread cliff, worth half the samples in the profile until it went.
  - *A per-context observer-token table.* The `ObservationRegistrar` still needs a key-path object as its identity token, one per (context, property); each `Context` now keeps them in an array indexed by the property, created on first use (the array itself is allocated on the first token, so a context nobody observes pays nothing). The table is guarded by the model's `Reference` lock — a leaf lock every tracked read already takes to load the live context — and `Reference.liveContextAndObserverToken(_:)` resolves the context and the token in that one window, so the read has its token before it touches the hierarchy lock and pays no extra acquisition. That ordering matters: **a tracked read registers with the registrar before it reads the value**, as Apple's own `@Observable` accessors do. `withObservationTracking` records accesses during its body and installs the observers only after the body returns, so a write from another thread that lands between a read and the end of the body is missed by Apple's API regardless of what SwiftModel does — SwiftModel's own observation paths (`Observed`, memoize, `@ObservedModel`) close that window with the gap shadow, plain `withObservationTracking` cannot. What the read order controls is how wide that window is: a first cut of this change registered after the unlock (to keep the registrar out of the hierarchy lock, which had doubled the 2- and 4-thread cost of the shared-tree rows when called inside it), and a reader/writer race — one tracking body against one write at a randomised nanosecond-scale delay, 3000 rounds — measured 0.9 % of read-before-write rounds ending stale with no `onChange`; registering first brings that back to Apple's floor (~0.03 %, the same as before this change). That race is not kept as a test because the floor is inherent to `withObservationTracking` and it fails at the floor's rate; the invariant is documented at `Context.trackedRead` instead. The write side fetches its token under the same leaf lock (hierarchy lock → Reference lock is the established order), which is the +25 ns between this write's 819 ns and the 794 ns it measured before the fix.
  - *`onModify` callbacks and exclusions keyed by index.* Callbacks registered on tracked properties live in a second, `Int`-keyed store (`propertyModifyCallbacks`) with its own `hasPropertyModifyCallbacks` flag, so the no-observer write checks a `Bool` and never hashes a key path; `excludeFromModifications` records indices. Synthetic paths — environment and preference storage, memoize sentinels, the parents relationship — keep the key-path-keyed `modifyCallbacks`. Registration APIs that arrive with a key path (`onModify(for:)`, `excludeFromModifications`, `touch`, undo restore) map it to an index once, through a per-context copy of `_trackedPropertyKeyPaths` (`trackedIndex(of:)`, identity first then structural, so an appended or generic-type key path resolves too); the computed static is never rebuilt per access.
  - Tuple (parameter-pack) properties are the one exception in shape: Swift 6.3's SILGen crashes lowering any apply whose argument is a `(repeat each T)` value — the caller-owned yield #64 hit, and now the closure projection too — so their overload evaluates the key path up front and writes through `Context`'s coroutine form, passing the index alongside so the observer token and callbacks are still index-keyed.

  What a reader notices: reads and writes from several threads to unrelated models — parallel tests, a background parser writing its own tree while the UI reads another — no longer slow each other down, and everything single-threaded is 10–20 % faster. Behaviour is unchanged: observation registration, `willSet`/`didSet` ordering, the `isSame` short-circuit, post-lock callback order, `TestAccess` value-update ordering and lock order, undo, batched updates, `withUntrackedModelReads`, destructed / last-seen reads and memoize / `Observed` dependency collection all see the same calls. Generic `@Model` types, `@Model` nested in generic types, `let` / `@_ModelIgnored` / computed / private / `didSet` properties interleaved with tracked ones, and tuple properties are pinned by new tests (`IndexKeyedAccessTests`). The old key-path-taking `_ModelSourceBox` read/write subscripts and the `_stateObserverKP` caches are removed; `Examples/` embed their own copy of the library and are untouched.

- **The duplicate-`withAnchor()` diagnostic now offers `returningAnchor()` before the nested scope, and names the shape each one fits.** 1.0.16's message listed three ways out in the order child / nested scope / `returningAnchor()`, with the last framed conditionally ("if the test only needs a second live model that the scope should not track"). A downstream author with two peer backends (anchored together and wired by closures in both directions) read that message, took the nested-scope route, and reported afterwards that they had nested "because that's what I knew, not because I'd compared": the option that actually fit their test was the one they skipped past. Their test asserts through one backend only and drives the other over HTTP, so the other never needed tracking — `returningAnchor()` keeps it live and injected without the nested closure that reshapes every test body in the file. The two options now lead with the situation rather than the mechanism: `returningAnchor()` for peers that must run at the same time where the test asserts through one of them, a nested scope for phases that follow one another (snapshot from one root, restore into a fresh one). No behaviour changed — the same three ways out, ordered and described so the reader can tell which is theirs. `Docs/Testing.md` carries the same ordering.

  The same report closed the open question behind these ways out: whether a nested `settle()` drains the *outer* root's in-flight work. It does — measured downstream with two roots whose `onActivate` parks on a shared `TestClock` and spawns a follow-on task on waking, advanced and settled from the inner scope only; the outer root came out fully drained, chain included. Nesting is awkward, not wrong. That, plus `returningAnchor()` covering the live-but-untracked peer, is why multi-root scopes stay unbuilt: the bar remains a test where *both* roots need tracking and exhaustivity at once, and no one has one.

---

## [1.0.16] — Existential `@Model` storage + second-`withAnchor()` reporting

### Fixed

- **A second `withAnchor()` in one testing scope is now reported instead of silently dropped.** A scope tracks exactly one root — `expect`/`require` wake on that root's `TestAccess`, exhaustion is checked against its tree — so `_PendingModelTestScope.register` refused any later registration. It refused it silently, and nothing retained the `ModelTester` built for the rejected model, so it was deallocated on return from `withAnchor()` and its context torn down. What the author saw was a live-looking model whose writes and events vanished, whose dependencies fell back to their test values, and an `expect { }` that timed out on stale state — with nothing pointing at the anchor. The second `withAnchor()` now reports an issue at its own call site naming both models and the first one's source location, and lists the three ways out: make the second model a child of the anchored root, give it a nested `withModelTesting { }` scope of its own, or anchor it with `returningAnchor()` outside the scope's tracking. The rejected root is also torn down there and then rather than in the tester's `deinit`, which would otherwise run an exhaustion check on a model the scope never tracked and report a second, misleading failure.

  This one cost a downstream author hours, twice, and it published a wrong design constraint in between ("a second anchored root is untestable" — it is testable, in its own scope). It was also live in this package, in four tests that the new diagnostic turned up immediately: the two lock-order smoke tests (`HierarchyLockOrderDeadlockTests`, `MemoizeLockOrderDeadlockTests`) anchor a deep hierarchy 30 and 40 times in a loop, and only iteration 1 was ever connected — every later iteration was torn down on return while `settle()` kept waiting on iteration 1's scope, so each was doing a thirtieth/fortieth of the concurrent activation its author intended; they now open a `withModelTesting { }` scope per iteration. `PostTransactionActivateTornReadTests.concurrentMixedChildWritesAndReads` anchored two peer hosts to drive both child-write shapes at once, so half the concurrency it was written to exercise was running against a dead context; the two hosts are now children of one root. `FrozenChildObservationTests` and `PendingConstructionBoundaryTests` each anchored a second model only to compare `modelID`s and now use `returningAnchor()`.

- **Fixed a data race on `TaskCancellable.hasStartedRunning`.** The `LockIsolated<Bool>` box behind it was a `var` installed after `self.init` under the instance lock, but read *without* that lock, on the theory that a reader racing the install sees `nil` and reports the safe default (`false` — settle keeps waiting). The value was indeed always safe; the reference read was not, and it is a data race whatever it returns. TSan caught it on this PR's run: `TestExecutorDrive._driveToStableFixpoint` → `AnyContext.hasPendingStartTask` → `Cancellations.hasPendingStartTask` reading the field while a `forEach` task registration wrote it. Latent since 2026-05-22 and only reachable in volume once the drive began polling `hasPendingStartTask` on every fixpoint pass; the loop-stress test fixes in this PR (30 and 40 *live* hierarchies where only one used to be anchored) raised the hit rate enough to surface it. The box is now created by the convenience init, passed into the designated init, and held as a `let` assigned before `cancellations.register(self)` publishes the instance — the window is removed rather than defended, and the observable value is unchanged.

- **A `@Model` can now store an existential (`any P`, `Any`, or a struct wrapping one) and assign it in a user-written `init`.** Previously a user-written init materialised the model's `_State` struct in Swift's phase-1 init — before the init body ran — and padded every property the body had not assigned yet with `_zeroInit()`, a raw memset. Zero bytes are not a valid value for every type: for an opaque existential they are a null metadata pointer, and the placeholder crashed the process on its very first copy (inside `_zeroInit` itself, `OpaqueExistentialBox::initializeWithCopy`). Because the crash took down the whole test host, every other suite in the process reported `Exceeded max restart count`, which made it look like unrelated failures. This was the third distinct crash from the same placeholder (after the class-reference `_genesisState` and `clear()` cases fixed earlier), so the placeholder is gone rather than special-cased once more.

  The construction frame (`PendingStorage`) is now kept by the `Reference` until every property without a default value has been assigned. Property reads and in-place mutations in the init body go through the frame, whole-value assignment stores into it, and `_State` is built the moment the last required assignment lands — synchronously, inside the init body, so no placeholder value ever exists and no bit pattern is ever fabricated. Memberwise inits and user inits whose every property has a default are unaffected (the frame is complete at construction and `_State` is built at once, as before). The `@_ModelTracked` accessors gain a `nonmutating set` alongside `_modify` so plain assignment never has to read the property first; `_makeState` now returns `_State?` and reports which property is missing. A user init that *never* assigns a required property used to get silent zero bytes (`0`, `""`, a null reference); it now traps at the first whole-state use — anchoring, copying, or reading `_modelState` — naming the model and the property. `Reference.state` is backed by a raw allocation so the read path still borrows the struct in place; the only new cost is one predicted branch on a `Bool`.

  `_zeroInit()` and the unconstrained public `ModelContext.init()` are removed; the no-argument init remains only for models with no tracked properties (`_ModelState == _EmptyModelState`). Regression coverage in `ExistentialPropertyTests` (memberwise, user-init, defaulted, optional, class-bound, `Any`, wrapped-struct, plus an init body that reads, mutates in place, assigns a child model, a collection and a `didSet` property before the frame is complete).

---

## [1.0.15] — Scope-named exhaustion failures + inherited exhaustivity default

### Changed

- **A nested testing scope now inherits the enclosing scope's exhaustivity instead of resetting to `.full`.** `withModelTesting` and `.modelTesting` always read the scope they are nested in — `_withModelTestingImpl` and `provideScope` both resolve the modifier against `_ModelTestingLocals.scope?.exhaustivity ?? .full`, and relative modifiers (`.adding`/`.removing`) composed correctly. But the *default argument* was `.full`, and `.full` is an absolute preset (`Self { _ in .full }`) that discards its base by construction — so `.full.apply(to: .off) == .full`. A scope that stated no opinion was therefore the one case guaranteed **not** to inherit: `await withModelTesting { … }` inside a `@Suite(.modelTesting(exhaustivity: .off))` silently ran at full exhaustivity. The default is now the new `Exhaustivity.inherited` identity modifier (`Self { $0 }`) for `withModelTesting(exhaustivity:)`, `.modelTesting(exhaustivity:)`, and bare `.modelTesting`. Top-level scopes are unaffected — with no enclosing scope the implicit base is still `.full` — and `exhaustivity: .full` still resets deliberately.

  This was a real trap, not a theoretical one: it was hit and worked around **twice, independently, in the same downstream repo**, each time ending in the same `(exhaustivity: .off)` patch, and both times it only surfaced once a model under test started sending events — until then the affected tests had been running at an exhaustivity nobody had chosen. Three things say it was an oversight rather than a decision: the positional overload's own documentation already promised the opposite ("nested calls compose rather than reset"), `dependencies` in the very same function inherit with a comment saying so, and trait-level composition worked. Note this is a semantic change for anyone who *relied* on the reset — though a survey of every call site in this package and in the largest known consumer found not one that omitted the argument, so in practice it is behaviour-neutral. Someone who wants a reset inside a laxer suite should write `.full` explicitly.

### Fixed

- **An exhaustion failure under an overriding scope now names the scope that set the policy.** The failure was reported at the `withAnchor()` line and mentioned neither the effective exhaustivity nor where it came from, so a nested scope running at an exhaustivity the enclosing suite did not ask for produced a bare `Event … was not handled` with nothing to connect it to the policy. The evidence that this is more than cosmetic: a downstream author debugged the trap above far enough to ship a *correct* workaround and still recorded the wrong mechanism in a code comment — "the suite trait does not reach into it" — when the trait reaches in fine and the default threw the resolved value away. `withModelTesting` already captured its own `#fileID`/`#line` and dropped them unused; they now feed a provenance note appended to the scope's exhaustion failures, naming the resolved exhaustivity, the scope's source location, and the inherited value it overrides. The note is attached only when the scope actually overrode what it inherited, so ordinary failures are unchanged.

---

## [1.0.14] — Completion-debounced settle fixpoint + grace-scaling revert

### Fixed

- **The settle fixpoint's grace now debounces against executor COMPLETIONS, closing the premature-fixpoint gap the grace scaling was (wrongly) reaching for.** The quiet window measured silence since the last model write or executor *enqueue* — but a task suspended at `Task.yield` ends its job (executor reads idle) and re-enqueues only after a scheduler hop, and the last enqueue was stamped *before* that job ran, pre-aged by its queue-wait plus run time under load. So at the completion instant the window could already be expired, and `settle` declared a fixpoint inside the completion→re-enqueue gap with a child's chain still mid-flight — `settleIsLoadIndependentAcrossChildTasks` flaking on saturated CI runners, plain-parallel and TSan alike. The grace now debounces against `max(model activity, executor enqueue, executor completion)`: a completion is direct evidence the model just did work, so quiet must last a full grace *after* it. This is the corroborate-quiet-with-completed-work fix — evidence-based, load-independent, and it widens nothing.

- **Reverted 1.0.13's settle-grace scaling — the quiet window is a convergence threshold, not a tolerance.** Scaling `_settleGraceNs` by `SWIFT_MODEL_TIMEOUT_SCALE` was framed as measurement calibration for uniformly-slow environments, and the field falsified it within a day: at a consumer's scale 5 the quiet bar became 150 ms, and a model in a legitimate tight retry loop — whose activity gaps clear 30 ms but not 150 ms under a full parallel test plan — could never reach a settle fixpoint again. Two of that consumer's grace-window tests hung deterministically into their 120 s per-test allowance across three consecutive CI runs, the last on a fully idle machine. The grace is back to a fixed 30 ms at every scale, with the law recorded at the definition: every millisecond added to the quiet window excludes another class of legitimately-busy model from settling, and scaling it couples settle's convergence to machine congestion — the disease the drive exists to avoid. The rare TSan premature-fixpoint tail that motivated the scaling is accepted and documented instead; a future fix must corroborate quiet with completed-work evidence, never widen the window. `_expectGraceNs` is unaffected — it gates only *when a failure may be declared* (deferral), never whether a wait can converge.

---

## [1.0.13] — Evidence-based drive verdicts + cancellation-silent test reporting

### Fixed

- **A cancelled `settle()` no longer reports `settle() timed out: model never reached a fixpoint`.** On the executor-drive path, `_driveToStableFixpoint` returns `false` for *both* the hang watchdog and Task cancellation, and `waitUntilSettled` reported the fixpoint failure for either — so when the `.modelTesting` trait cap (or an external kill such as `xcodebuild`'s per-test allowance) cancelled a test with a settle in flight, the genuine `[TRAIT timeout]` was buried under a misleading secondary issue whose diagnostics pointed at whatever model task happened to be active. The wall-clock path always suppressed its `.cancelled` outcome for exactly this reason ("the trait already reported"); the drive path now checks `Task.isCancelled` and does the same. Surfaced by a downstream field report: a 6-target parallel `xcodebuild` plan where trait-cap teardowns showed up as 7 recurring "never reached a fixpoint" failures, sending the investigation chasing the named model task instead of the cap. `CancelledSettleReportingTests` pins it deterministically (cancel-before-settle → `false` with no recorded issue; verified red pre-fix).

- **External cancellation no longer masquerades as a `[TRAIT timeout]`.** `_withTestTimeout`'s parked watchdog children (the inactivity window and the absolute ceiling) also unpark when the task is *cancelled* — an external kill such as `xcodebuild`'s per-test allowance, or a parent teardown — and used to race the body's slower cancellation unwind through `group.next()`. When a watchdog won, it stamped a spurious `[TRAIT timeout]` (or an absolute-ceiling report claiming the full ceiling span) over the real cause; observed in the wild as a "ran 1500 s" ceiling message inside a test run that was only 280 s old, and as dozens of echoed `[TRAIT timeout]`s in a run whose true failures were `Time limit was exceeded: 120 seconds` allowance kills. Watchdog children now return a verdict-free `.cancelled` when their unpark was cancellation, the consumer skips those and keeps waiting for the body, and the body's own `CancellationError` (or value) surfaces the real outcome. `externallyCancelledTraitCapDoesNotReportTimeout` pins it; the genuine window/ceiling paths are unchanged and stay covered by the existing timeout meta-tests.

- **The drive's "never reached a fixpoint" verdict is now evidence-based, not wall-clock.** The old design failed a settle at a fixed 120 s watchdog — a wall-clock discriminator that conflated two opposite conditions: a genuine runaway (which deserves to fail *fast*) and a healthy wait merely slowed by load (which must not fail *at all*). The same downstream field report exposed both edges at once: six test bundles under parallel `xcodebuild` starved the one shared main thread that the fixpoint check's observation drains empty onto, pushing perfectly healthy settles past 120 s into false "never reached a fixpoint" failures. Scaling the watchdog would have been another round of timeout-hunting; instead the discriminator is now **work, not time**, in the same spirit as the drive itself:

  - **Runaway = unbounded same-site reactive work.** A wait fails when a single reactive call-site (`node.onChange` / `node.forEach`) accumulates `_settleRunawayFireBound` deliveries (50 000; meta-tests override it) *within that one wait* while still firing — evidence no healthy wait can produce, because a healthy wait's pending work is bounded no matter how slowly load lets it drain. Load can only make the verdict *later*, never *wrong*, and interactively it lands in milliseconds instead of 120 s (the meta-test's feedback loop fails in ~0.1 s, with the runaway callout naming the offending call-site). This is Update 26's runaway *diagnostic* promoted to the *trigger* — and wiring it up exposed that `_onChangeImpl`'s delivery loops never called `reactiveBodyFired` (only `_forEachImpl` did), so an `onChange` feedback loop was invisible to the callout too; both loops are now instrumented.
  - **A healthy-but-slow wait now just waits.** No wall-clock verdict remains on the fail path. The only remaining deadline is a last-resort *termination* ceiling (2× the trait cap's absolute ceiling, derived from the trait's own constants rather than a new free number) covering contexts with no trait cap (`withModelTesting`) and non-reactive stalls; wherever the trait is present, its more specific inactivity-watchdog/ceiling diagnostics always fire first — and settle stays silent on that cancellation (see the entry above).
  - **The trait cap's inactivity watchdog now sees every progress conduit, so it stops mis-killing main-starved healthy tests.** Its probe was executor activity alone; a test legitimately parked on a slow main-thread drain showed "no activity" for the whole stall and was cut down at the cap — the trait-timeout cascade in the field report. The probe is now the union of executor activity and the test's `progressNs` (model writes/events, main- and background-queue drain stamps — the same conduits the fixpoint check waits on), so only a test where *nothing of its own* moves for a full window trips the cap.

  `DriveRunawaySettleTests` pins the runaway verdict end-to-end (feedback loop → evidence-based fail → quench → settle recovers); `TraitProgressSignalTests` pins each progress conduit; `driveBoundsKeepTheirOrderingAtEveryScale` pins the scale-invariant orderings (trait window < `waitUntil` backstop < trait ceiling < drive termination ceiling).

- **`settle`'s fixpoint grace now scales with `SWIFT_MODEL_TIMEOUT_SCALE`, matching `_expectGraceNs`.** The 30 ms quiet window that decides "the model is done" was the one quiescence measurement that didn't scale: on an environment whose execution is uniformly slower (the TSan job's 5–15× slowdown on a 2–3-core runner), a normal mid-chain scheduling hop of a few ms spans tens of wall-clock ms and read as genuine quiet, letting `settle` declare a fixpoint with a child's chain still in flight (the `settleIsLoadIndependentAcrossChildTasks` TSan-CI flake). Measurement calibration, not a deadline — settle still never fails on wall-clock; at scale 1 nothing changes.

- **A deadlock in model code no longer hangs a test forever: the `.modelTesting` wall-clock cap now has an absolute ceiling behind its inactivity watchdog.** When the executor drive is installed (the default on macOS 15+), the 30 s cap is not an absolute deadline — `ModelTestingTrait` wires it to `activityProbe = { exec.activityNs }` and it becomes an *inactivity* watchdog. `_DrainTestExecutor.activityNs` returns `now` whenever `outstanding > 0`, and a deadlocked job never returns from `runSynchronously`, so `outstanding` never drops: the probe reports "actively working" forever and the window never elapses. **The hang detector is disabled by the hang.** Measured before this change: two model tasks deadlocked against each other ran ~8 minutes with no result and no `[TRAIT timeout]` against a 30 s cap, and would have run indefinitely. Only an out-of-process timeout (e.g. `xcodebuild`'s `-default-test-execution-time-allowance`) could end it — which is why the deadlock fixed in `#52` presented downstream as a silent 60-minute CI wedge rather than a test failure.

  The `outstanding > 0 ⇒ now` rule is **not** the bug and is deliberately left alone: it exists so a healthy-but-slow test whose jobs queue behind hundreds on the shared drain queue doesn't trip, and a process-global activity signal was already considered and rejected upstream because it stops catching one hung test while the rest of the suite is busy. Telling a deadlock apart from a long computation is undecidable in general, so rather than make detection cleverer — and risk failing healthy tests, which is worse than the hang — this only guarantees **termination**: an absolute ceiling at `10 ×` the window, which no test finishing in a sane time can reach. It scales with the window, so `SWIFT_MODEL_TIMEOUT_SCALE` carries through (the TSan job at scale 6 gets 6× it too).

  Hitting the ceiling is *diagnostic*, and its message says so: reaching `10 ×` the window while the watchdog never fired means the executor claimed to be busy the entire span — a job entered `runSynchronously` and never returned — which is a deadlock signature, not slowness. The message names the likely cause (lock-order inversion) and points at `sample <pid>`.

  Verified red→green on a real deadlock: two model tasks taking two locks in opposite orders previously hung indefinitely and had to be killed; they now fail at the ceiling with the diagnostic. `withTestTimeout_absoluteCeilingFiresWhenActivityProbeNeverGoesStale` pins it deterministically by handing `_withTestTimeout` a probe that never goes stale — exactly what a deadlocked executor reports — so the regression test needs no real locks and no timing luck.

### Performance

- **The locked `dynamicMember` projection is no longer the cost it was, and the O(N) traversal that wraps it got cheaper than it was *before* the lock landed.** The read-path use-after-free fix below (`#50`) paid for its correctness with a weak `_context` load plus two closure-based lock acquisitions on every read that reaches `_ModelSourceBox.subscript(dynamicMember:)`. Three changes, none of which touch the locking discipline itself:

  - **`Reference` now caches the hierarchy lock strongly** (`_hierarchyLock`), maintained in exact lockstep with `_context` at the only two sites that assign it. `_context` has to stay `weak` — the Context holds the Reference strongly, so a strong back-reference would be a retain cycle — but the lock is a *leaf* object that references nothing, so holding it strongly is cycle-free and gives `withHierarchyLockIfLive` the one thing it actually needs. `swift_weakLoadStrong`'s side-table traffic measured ~43 ns/read on its own.
  - **Both lock acquisitions use explicit `lock()`/`unlock()`** instead of `NSLocking.callAsFunction`, whose underlying `withLock<R>` is a non-inlinable generic in Foundation — a real call plus a reabstraction thunk per read. `Reference.context`, the hottest resolution on *every* read path, gets the same treatment: 68 → 17 ns for the nil case.
  - **`threadLocals.withValue(true, at: \.forceDirectAccess)` is replaced by a direct-field `withForceDirectAccess` scope** at all six traversal sites. The generic helper applies a `ReferenceWritableKeyPath` three times per scope (one get, two sets), each a `swift_getAtKeyPath`/`swift_setAtKeyPath` runtime call: **275 ns per scope**, several times the cost of the `.id` read it wraps. Direct field access is ~2 ns. Same precedent as `withUntrackedModelReads`, which already avoids the helper for the same reason.

  **Measured in Release on one machine**, `DynamicMemberPathBenchmark`, ns/op, two runs per arm:

  | read path | pre-`#50` | `#50` | now |
  | --- | --- | --- | --- |
  | pre-anchor (`context == nil`) | 165 / 166 | 269 / 270 | 171 / 167 |
  | snapshot (frozen copy) | 163 / 158 | 171 / 170 | 126 / 121 |
  | `forceDirectAccess`, keypath TL scope | 379 / 374 | 535 / 546 | 468 / 451 |
  | `forceDirectAccess`, direct TL scope | 96 / 96 | 256 / 261 | 176 / 169 |

  Pre-anchor is fully back to its pre-`#50` cost. Snapshot reads end up *below* it — they never took the hierarchy lock, but they do resolve `reference.context` on the way in. The last row is the one that multiplies across an O(N) reconciliation walk, and it is the honest before/after for the traversal: the walk used the keypath scope before, so its real per-element cost was **374 ns and is now 169**. Against a like-for-like scope, `#50`'s remaining charge is ~73 ns of lock acquisition, down from ~165 — the rest is the lock pair itself and is inherent to the fix. The anchored+tracked path is untouched throughout; it already locks via `context[statePath:observeCallback:]`.

  **What was considered and rejected:** hoisting the lock to the traversal via the `hierarchyLockHeld` flag, as the `#50` entry proposed. Two problems. The flag is not universally available — `updateContext(for container:)` and `updateContextForContainerCollection` do always hold the lock, but the same visitor code runs with `hierarchyLockHeld: false` from the initial anchor walk, and `ModelContainer.visit` / `subscript(cursor:)` have no way to know. More importantly, holding the lock is not the same as holding *this element's* lock: an element encountered mid-walk may still be anchored in a **different** hierarchy, guarded by a different lock — a case this codebase explicitly anticipates via the `existing.lock === self.lock` guards in `findOrTrackChild` and `childContext`. `withHierarchyLockIfLive` locks that element's own hierarchy; a `hierarchyLockHeld` skip would lock nothing relevant and reopen exactly the use-after-free `#50` closed. The remaining ~44 ns on the live path is the lock acquisition itself and is inherent to the fix.

---

## [1.0.12] — `reference.state` use-after-free sweep + `TaskCancellable` lock-order deadlock

### Fixed

- **`TaskCancellable.init` no longer resolves `context.cancellations` while holding its own lock, closing an AB-BA deadlock between the hierarchy lock and a task's `NSLock`.** The capture-list expression `[weak cancellations = context.cancellations]` sat *inside* `lock { }`, and capture lists are evaluated at closure-formation time — i.e. inside the enclosing critical section. Since `AnyContext.cancellations` takes the per-context hierarchy lock (**H**) and the instance lock is **T**, registering a task ran **T→H**. Teardown runs the opposite order: a subtree replacement reaches `AnyContext.onRemoval` → `Cancellations.cancelAll()` → `TaskCancellable.onCancel`, which blocks on T — **H→T**. Two threads, opposite orders, permanent hang at 0% CPU. (That arm needs care to state correctly: `AnyContext.onRemoval()` drains its callbacks *outside* its own `lock`, so `cancelAll` looks unlocked and the arm looks refuted. What supplies H is the enclosing `node.transaction`, which holds it across its entire body.) The registry is now resolved once into a local before the lock and captured from there, making the order uniformly H-before-T; this costs nothing, since `init` already needed that value on its first line.

  Fourth in the family after the `reduceHierarchy` (1.0.6) and `memoize` first-access (1.0.7) inversions, but **materially different in reach**: those two inverted against the `TestAccess` write lock, which does not exist in production (`ModelAccess.acquireWriteLock()` is a no-op there), so they could only ever wedge a test plan. This pair is the hierarchy lock and a plain `NSLock`, **both of which exist in a shipping app** — so this was a latent production hang. It remains *unobserved* in production; the test drain executor raises the odds by tearing down several models' tasks at once.

  Landed on the **cycle**, not on a rate: the inversion is verifiable by reading the two call sites, and a wedged process was captured (0% CPU, two `sample`s 44 s apart on identical frames). A downstream A/B initially measured 4 wedges in 51 unfixed runs against 0 in 90 patched, but the unfixed arm later failed to reproduce on re-run, so **those counts are deliberately not cited as evidence** — a lock-order cycle and a captured deadlocked stack are not rate estimates. `CancellableLockOrderDeadlockTests` is a concurrency smoke test in the manner of its two predecessors; the durable guard is the ordering itself.

  Worth recording for whoever meets this class next: swift-model's own inactivity watchdog **cannot** catch it. `_DrainTestExecutor.activityNs` reports `now` whenever `outstanding > 0`, and deadlocked jobs stay outstanding forever — so the mechanism built to catch hangs is blind to this one. Only an out-of-process timeout (e.g. `xcodebuild`'s `-default-test-execution-time-allowance`) fires.

- **`checkExhaustion` now deep-copies the two state trees under `TestAccess.lock` before diffing them, fixing a data race in the test harness.** It already read `expectedState` / `lastState` out under the lock — but copying the *root* is not enough. `didModify` updates `lastState` by mutating the existing frozen tree **in place** (`_writeToFrozenState`, installing freshly-built frozen child references), so a root copy still shares those mutable `Reference` objects. The diff must run *outside* the lock (`diffMessage` walks state via `customMirror`, which re-enters the lock and would deadlock cross-thread), so it was walking a tree another thread was still editing — reading `Reference`s published *after* our lock acquire, hence with no happens-before edge to us. ThreadSanitizer reports it as `Reference.context.getter` / `Reference.isSnapshot.getter` racing `Reference.init` under `_ModelSourceBox.init(frozen:id:)`.

  `frozenCopy` rebuilds every node while preserving each `modelID`, so layer 2's identity-only diff is unaffected. Cost is one deep copy per exhaustion check (per `expect`), versus `didModify`'s existing per-write copy of just the changed value — the cheaper side of the trade, since writes outnumber `expect`s.

  **Unlike #48 and #49, this one is proven against a reproduction.** A probe driving 180 reactive `expect` resolutions against three concurrent OS-thread writers, under `--sanitize=thread`: **9/9 unfixed runs reported it (74 reports total, 3–14 per run); 6/6 fixed runs are clean.** The unfixed arm was re-confirmed at the end of the session, after the fixed runs, so the difference is the change and not the machine conditions. Test-harness only; no library behaviour change.

- **`_ModelSourceBox.subscript(dynamicMember:)` now projects state under the hierarchy lock, closing a use-after-free on the *read* path.** The getter checked `reference._stateCleared` and then evaluated `reference.state[keyPath: path]` with no lock at all, while `Reference.clear(ifGeneration:)` swaps `state` for `_genesisState` under that lock. This is the same **memory-safety** bug class as the write-path fix below, mirrored onto reads: a key-path projection loads the slot and only *then* retains what it loaded, so a clear that drops the old state's last reference in between hands that retain an already-freed object. The `_stateCleared` check and the projection now happen in one locked scope — splitting them only moves the TOCTOU — and `reportIssue` stays outside the lock, since it can re-enter model reads. Snapshot references short-circuit before the lock: `clear()` only ever runs against a Context's own reference, a snapshot has none, and `_snapshotLifetime` is an immutable `let`.

  ThreadSanitizer had only ever reported the `_stateCleared` / `_hasGenesis` halves of this, because those are plain `Bool`s it can see; the dangerous projection on the next line is inside uninstrumented `libswiftCore` and structurally invisible to it — the same blind spot documented for the write path.

  The safety of `withHierarchyLockIfLive` here rests on every `clear(ifGeneration:)` running while its context is still discoverable. That was **verified rather than assumed**: instrumenting `clear` to count calls with a nil `_context` found **0 of 8700+** across the full suite. Worth stating explicitly, because the doc comment this fix replaces made a synchronisation argument that turned out to be false.

  **Cost, measured in Release (min of rounds):** pre-anchor reads ~+64% (167 → 274 ns/op) and `forceDirectAccess` reads ~+48% (370 → 548 ns/op); snapshot reads are unchanged thanks to the short-circuit, and the anchored+tracked path is untouched because it already locks via `context[statePath:observeCallback:]`. `forceDirectAccess` wraps the per-element `.id` reads in collection reconciliation, so this is O(N)-traversal cost and was tracked for follow-up. Landed on correctness grounds ahead of that optimisation; see the Performance entry above for how it was recovered — **not** by the hoist-to-the-traversal approach suggested here, which turns out to be unsound.

- **Every `@Model`-child write path now projects the stored child under the hierarchy lock before re-activating it.** Each of those paths runs its `stateTransaction` (read → mutate → write back, all locked) and then, *after* releasing the lock, re-reads `reference.state[keyPath:]` to activate the freshly-anchored child. Four of the five such reads were unlocked, and that is a **memory-safety** bug rather than a staleness one: a key-path projection loads the slot and only *then* retains what it loaded, so a concurrent writer that drops the old child's last reference in between hands that retain an already-freed object. Multi-word stored values (an `IdentifiedArray`, say) can additionally be read half-updated. The fixed sites, all now routed through the new `_ModelSourceBox._snapshotUnderLock` helper — which is also where the rationale lives:
  - `subscript<T: Model>(write:access:)` — both the `child.context !== newValue.context` guard *before* the transaction and the `context?.onActivate()` re-activation after it.
  - `subscript<T: ModelContainer>(write:access:)` — the `.activate()` re-activation.
  - `_performContainerCollectionSet` — the `for element in …` re-activation loop.

  `_performCollectionSet`'s loop already took the lock (6c9ca91); that fix simply missed the other four sites. The lock is held for the projection **only** — `activate()` / `onActivate()` still run outside it, so re-activation ordering and lock-hold duration are unchanged, and a snapshot may still be stale by the time it is activated (harmless: `onActivate()` refuses to resurrect a concurrently-destructed context).

  Evidence: a production `SIGSEGV` whose faulting frame is exactly this read — `swift_retain` ← `initializeWithCopy` ← `swift_getAtKeyPath` ← `closure #3 in _ModelSourceBox.subscript.setter` ← a `@Model`-child property `.modify`, with three sibling threads active in the same hierarchy.

  **Note for future work in this area: neither sanitizer can see this class of bug.** Both the load and the retain happen inside uninstrumented `libswiftCore`, so TSan and ASan are structurally blind to it. Measured on the unfixed code, the site was reached 24 000 times from four concurrent OS threads with zero reports from TSan, ASan or `MallocScribble`, and no crash. A clean TSan run is *not* evidence that an unlocked `reference.state[keyPath:]` read is safe.

- **`expect`'s post-await reads of its `EvalSnapshot` now take `TestAccess.lock`, closing a data race in the test harness.** The evaluator writes `EvalSnapshot` (`failures`, `passedAccesses`, `capturedValueUpdates`) inside `TestAccess.lock`; `expect` then read two of those fields *without* the lock after `awaitPredicate` returned. The old doc-comment justified that with "the continuation-resume happens-before the await-return, so the final snapshot write is visible" — **which is wrong**. Resuming a continuation re-enqueues the awaiting task, and its executor is free to pick it up on a *different* thread than the one that ran the evaluator, leaving no edge between the write and the read. ThreadSanitizer reports it as `_evaluateExpect` (write, `TestExpect.swift:387`, under the lock) vs `TestAccess.expect` (read, no lock). The two offending reads — `capturedValueUpdates` on the `.passed` path and `failures` on the failure-reporting path — now copy out under the lock and work on the copy; `passedAccesses` was already read inside a `lock { }` block. The lock is *not* held across the reporting that follows, which would deadlock (`diffMessage` → `customMirror` → `willAccess` → the same non-cross-thread-reentrant lock).

  **The fix is unproven against a reproduction, and this entry does not claim otherwise.** The race was observed three times across two sessions, always with the same signature, but it is rare and its rate is not stable: an interleaved A/B (6 runs per arm, same probe load, same invocation, one session) saw **zero** occurrences on the *unfixed* baseline arm, so the six clean fixed runs establish nothing. The change is made because the synchronisation argument it replaces is demonstrably false, not because a red turned green. Test-harness only — no library behaviour change; the copied values are identical to what the unlocked reads produced, and the full suite is green serial, parallel, and under the TSan gate.

### Tests

- **`CancellableLockOrderDeadlockTests`** drives the H/T inversion above from both shapes that reach it: back-to-back subtree replacements inside a single transaction (the second teardown's `cancelAll` landing while the first rebuild's activation tasks are still registering), and sibling subtrees replaced together so the overlap happens between contexts rather than within one. A deadlock here does not fail the test, it hangs — so reaching the end is the assertion. Same smoke-test posture as `HierarchyLockOrderDeadlockTests` and `MemoizeLockOrderDeadlockTests`.

- **`DynamicMemberPathBenchmark`** measures the three read paths that route through `_ModelSourceBox.subscript(dynamicMember:)` — pre-anchor, snapshot, and `forceDirectAccess`. None of them were covered by `ReadPathBenchmarks`, whose every case is an anchored+tracked read through `context[statePath:observeCallback:]`; that gap is why the locked-projection fix above initially looked free when it was not.

- **`PostTransactionActivateTornReadTests`** drives every one of the above sites from concurrent writers and asserts that each stored child id is one the test actually wrote — an assertion that a projection reading freed or half-updated state would fail. Because the sanitizers are blind here (see above), these are concurrency *exercise* tests, not race detectors; the durable guard is that all five reads now go through `_snapshotUnderLock`.

- **Every shorter-than-default `waitUntil(..., timeout:)` is gone; those waits now inherit the scaled 5 s default.** `waitUntil` is only load-tolerant when the executor-drive is installed — the drive keys failure on an *inactivity window* rather than wall-clock — and the drive is installed by `ModelTestingTrait` alone. A suite without `@Suite(.modelTesting)` falls back to the plain `timeout × SWIFT_MODEL_TIMEOUT_SCALE` budget, so a hard-coded value *below* the 5 s default is a fixed budget with no scheduler signal behind it, and scaling only stretches that smaller base. This surfaced as `ModelDependencyOverrideTests.sharedInjectedDepActivatedOnce` timing out on the `macOS (TSan)` job on 2026-08-13 (run 31711303262): its 3 s base became 18 s at scale 6 where the default would have given 30 s, and TSan's 5–15× slowdown plus parallel execution on a 2–3 core runner exceeded it. A bare `WaitUntilTimeoutError`, **not** a ThreadSanitizer report — the suite remains TSan-clean. A repo-wide audit found the same anti-pattern in three more drive-less suites, so all of them were converted:
  - `ModelDependencyOverrideTests` (23 waits at 3 s) — introduced wholesale when the file was added in 0335fc2, with no stated rationale.
  - `ReduceHierarchyTests` (8 waits at 2–3 s) — drive-less for the same `waitUntilRemoved` reason.
  - `MemoizeDirtyObservationTests` (8 waits at 2–3 s) — drive-less because `.backgroundCallIsolation` only swaps a `BackgroundCallQueue` task-local and installs no executor; five of these sit inside a 50-iteration loop, where any one slow wait fails the test.
  - Redundant `timeout: 5_000_000_000` arguments (exactly the default, hence no-ops) dropped in `MemoizeEdgeCaseTests` and `InheritCancellationContextTests`, plus latent sub-default values in the drive-*backed* `EnvironmentModelTests` / `PreferenceStorageTests` / `ContextStorageTests`, where they are ignored under the drive but would apply on fallback hosts.

  Deliberate *longer* budgets are untouched (`CancellationTests` 60 s, `DualRegistrarTests` 15 s, and the 10 s waits in `MemoizeDirtyObservationTests` / `InheritCancellationContextTests`). Test-only; no library change.

---

## [1.0.11] — Depend on swift-syntax by range, not `from:`

### Changed

- **The `swift-syntax` dependency is now a range, `"600.0.0"..<"605.0.0"`, instead of `from: "600.0.0"`.** swift-syntax bumps its *major* version once per Swift release (600 ≙ Swift 6.0, 601 ≙ 6.1, 602 ≙ 6.2, 603 ≙ 6.3), so `from: "600.0.0"` meant `600.0.0..<601.0.0` — a hard ceiling at Swift 6.0's swift-syntax that every consumer inherited. Because SwiftPM resolves package versions for the whole graph irrespective of platform conditions, that ceiling made SwiftModel unresolvable alongside any package requiring a newer swift-syntax (for example [swift-java](https://github.com/swiftlang/swift-java), which needs ≥ 603) on *every* platform, not just the one that pulled it in. The upper bound matches `swift-macro-testing` and `swift-snapshot-testing`, which are already in this graph declaring `"509.0.0"..<"605.0.0"`, so no single dependency is the binding constraint on swift-syntax. The macro plugin is verified against every major in the range: 600.0.1, 601.0.1, 602.0.0 and 603.0.2 all build warning-free and produce byte-identical macro expansions (every `SwiftModelMacroTests` snapshot passes unchanged on all four). Nothing about the minimum toolchain, the `swift-tools-version: 6.1` floor, or the `.macOS(.v11)` / `.iOS(.v14)` platform floors changes.

  Two source changes in the macro plugin were needed to compile across the range, neither of which affects generated code:

  - `ModelMacro`'s `ExtensionMacro` fallback path (used when `protocols` is empty, i.e. under MacroTesting) matched inheritance-clause entries with `String.contains(_:)` on the printed type. As of swift-syntax 603 that resolves to the macOS 13+ overload, which a `.macOS(.v11)` package can't use. It now compares the type's trailing identifier (`SwiftModel.Model` and `@unchecked Sendable` reduce to `Model` / `Sendable`), which is Foundation-free, availability-free, and no longer over-matches — `ModelContainer` used to read as a declared `Model` conformance.
  - Both `MemberMacro` conformances now implement `expansion(of:providingMembersOf:conformingTo:in:)`. swift-syntax 603 deprecates relying on the default that forwards to the `conformingTo:`-less form; the overload has existed since 600, so this compiles across the whole range. The added `protocols` parameter is unused — conformances are emitted by the `ExtensionMacro` conformance, which receives the same list.

---

## [1.0.10] — Don't force custom-dump's `FoundationNetworking` trait on consumers

### Changed

- **Linking SwiftModel no longer forces `swift-custom-dump`'s `FoundationNetworking` trait on your build.** SwiftPM enables a package trait if *any* dependent in the resolved graph asks for it, and SwiftModel's `swift-custom-dump` edge requested that package's *default* traits — which include `FoundationNetworking`, the trait gating its `NSURLRequest` / `URLRequest.NetworkServiceType` conformances. Because ours is a non-test edge it was sufficient on its own: no consumer could opt back out, not even by putting `traits: []` on their *own* custom-dump edge. SwiftModel uses neither conformance, so the edge is now declared `traits: []` (custom-dump declares exactly one trait, so this disables that one and nothing else). For SwiftModel's own builds it's a no-op — the test-only `swift-snapshot-testing` dependency unions the trait back on across the shared package identity, so the conformances stay available to the test suite. It matters for consumers that prune our test-only dependencies: an Android or WASM host linking SwiftModel now really does drop the trait, which on Android keeps the ~16 MB `libFoundationNetworking.so` out of the bridge's `DT_NEEDED`.

- **Dropped the last `OneState` naming leftover, and acknowledged the predecessor in the README.** The macro plugin's `@main` type was still called `OneStateMacroPlugin`, carried over from [One State](https://github.com/bitofmind/swift-one-state); it's now `SwiftModelMacroPlugin`. The type is internal to the plugin executable and referenced nowhere else, so this is a pure rename with no build-plan or API effect. One State has been archived with a notice pointing here, and the README's Acknowledgements section now records the lineage.

- **WASM CI now links a test executable instead of only compile-checking targets.** The `wasm` job previously ran two `swift build --target …` compile checks, because the test-executable *link* was blocked outright: `IssueReportingTestSupport` is a `type: .dynamic` SwiftPM product, WASI has no shared-library support, and SwiftPM materialises that product into any test build plan where it's reachable in the resolved graph — even when every consumer-side target dep platform-conditions it out. Upstream now offers a lever for exactly this: `OMIT_DYNAMIC_TEST_SUPPORT` (contributed as [pointfreeco/swift-issue-reporting#183](https://github.com/pointfreeco/swift-issue-reporting/pull/183), shipped in xctest-dynamic-overlay 1.11.0) demotes the product's linkage from `.dynamic` to automatic. The job sets it and now runs `swift build --build-tests`, so a WASM link regression fails CI rather than going unnoticed. The minimum `xctest-dynamic-overlay` requirement moves from 1.9.0 to 1.11.0 accordingly.

  Because `--build-tests` builds the whole package rather than named targets, the WASM build now also reaches the `SwiftModelBenchmarks` executable, whose harness is built on `DispatchTime` / `DispatchQueue.concurrentPerform` and doesn't compile for WASI (and would measure nothing meaningful on a single-threaded platform anyway). It's excluded from the WASI build alongside the non-essential test targets. This is why the `SWIFTPM_TARGET_WASI` lever stays even though `OMIT_DYNAMIC_TEST_SUPPORT` removed its original reason for existing.

  One follow-up is deliberately left open, noted in-place: `SwiftModelTests` could take the real `IssueReportingTestSupport` dependency on WASI instead of the `WASIBridgeIssueReporter` fallback, now that the product links statically. Not worth changing while the suite doesn't actually *run* on WASI — running it needs a WASI-native scheduler path for `GlobalTickScheduler`, which is GCD-backed.

---

## [1.0.9] — Concurrency-audit race fixes (TSan-clean) + macOS TSan CI gate

### Fixed

- **The thread-local pending-construction stack now keeps a hard per-construction frame boundary (same-type nested-construction bleed).** Init-accessor stores merged into the top `PendingStorage` frame purely by `_State` *type*, with no notion of which construction the frame belonged to. A same-type model construction beginning while another's frame was still open — reachable when a default-value expression in a user-written init (transitively, e.g. via a conditional factory/registry) constructs another instance of the same model type — merged its prologue stores into the outer frame and its pop then *stole* that frame: cross-instance value bleed, the outer construction's `pendingID` adopted by the wrong instance, and the outer construction re-evaluating default expressions it had already evaluated (observable with impure defaults such as `UUID()`/counters, and as doubled side effects). Two local rules now bound every construction without any macro-emission change: index 0's `_threadLocalStoreFirst` always opens a fresh frame, and a keypath collision in a middle/last store (the top frame already holds that property) opens a fresh frame — complete for same-type nesting because a given model type always fires the same defaulted-property accessor sequence. Same thread-local family as 1.0.8's stale-`latest` fix. New `PendingConstructionBoundaryTests` cover the two failing default-expression shapes and pin the toolchain orderings the design rests on (accessors fire only from prologue default evaluation in declaration order — even for properties the body assigns; `_$modelSource`'s pop fires in the prologue before the body, so nested same-type construction in an init *body* and throwing-init residue are safe by ordering, and now also by the frame rules on any toolchain that orders differently).

Concurrency-audit fixes (full-codebase race/deadlock review + ThreadSanitizer/AddressSanitizer passes; the full parallel suite ran 25 TSan warnings before, expected ~0 library warnings after):

- **Unlocked `Reference.state` reads no longer race `Reference.clear()` / concurrent writers (TSan-confirmed, torn-read class).** `state` is protected by the hierarchy lock, but three read paths ran outside any locked scope: `_ModelSourceBox._modelState.getter` (reached by deep-access visitors walking a value copy *after* `subscript.read`'s lock scope ended), `makeFrozen`/`makeLastSeen`'s whole-struct copies, and `_performCollectionSet`'s post-transaction re-activation loop. A concurrent collection write clearing a removed child could tear those reads (CoW/ARC hazard on a full `_ModelState` struct). All three now read under the live hierarchy lock via `Reference.withHierarchyLockIfLive` (no live context ⇒ no locked concurrent writer left to race).

- **Observation-registrar lazy publication was double-checked locking without atomics (TSan-confirmed).** The `RegistrarPair` is now created eagerly with the `RegistrarBox` (immutable `let` chain ⇒ the hot background-registrar read is lock-free *and* race-free — previously it was lock-free and racy); only `_main` stays lazy and is now read/written strictly under the hierarchy lock. The `cancellations` lazy accessor's identical unlocked fast path was removed (always locks now), and `cancelAllRecursively` snapshots the store under the lock. Read-path benchmark ratios unchanged.

- **`AnyContext.onActivate()` no longer resurrects a destructed context.** The unconditional `defer { modeLifeTime = .active }` let `_performCollectionSet`'s outside-the-lock re-activation loop (running over a possibly-stale element list) flip a concurrently-destructed context back to `.active` — a zombie with `isDestructed == false` forever that no teardown path revisits. Activation is now a guarded `.anchored → .active` transition only. (Same concurrent-collection-writer family as 1.0.8's `pendingActivation` fix.)

- **The last-seen TTL `clear()` is now generation-guarded (defense-in-depth).** `Context.onRemoval` schedules `reference.clear()` ~2 s out (TTL path) or into the deferred teardown callbacks (non-TTL path) with no re-anchor guard, while `Context.deinit` deliberately uses `clearStateForGeneration`. A re-anchor in that window would have its live state wiped by the stale task — under the *old* hierarchy's lock, disjoint from the new one's (data race + logic bug). Currently unreachable through the public API (the TTL task pins the old context, so re-anchor attempts are rejected as "already anchored" until it fires) — the new `clear(ifGeneration:)` removes the reliance on that subtle coupling.

- **`onChange(of:cancelPrevious: true)` now actually serializes bodies (ports `forEach`'s "Behaviour B").** It used to spawn the new body *before* cancelling the previous one and never awaited the old body's unwind, so a cancelled body's tail could interleave with (or land after) the next body — last-writer-wins on stale state, contradicting the documented `task(id:)`-analogous semantics. Now: cancel previous → await its full unwind (including defers) → spawn next; the final body is awaited before the outer task ends. Regression test mirrors the existing `forEach` body-race test.

- **`onChange` no longer has a registration gap.** Its `Observed` was constructed inside the spawned task, so a write landing before the cooperative pool scheduled the body was silently missed (with `initial: false`, the transition was dropped entirely). Construction is hoisted to the call site — registration completes before `onChange` returns, matching `forEach(Observed(...))`/`task(id:)`/the pack overloads.

- **`forEach(abortIfOperationThrows: true)` can no longer lose the abort.** The inner catch ran `cancelAll(for: abortKey)` *before* setting `hasBeenAborted`; a body that threw before the caller keyed the outer cancellable, combined with preemption before the flag store, left the outer iteration running despite the abort. The flag is now set first, so every interleaving is covered by either the keyed cancel or the caller's flag check.

- **Cancelling an `Observed` stream now sticks on the AccessCollector path (zombie-observer leak).** Cancel was a bare `reset { }`; an in-flight `performUpdate` (queued on the background call queue or as a writer's post-lock callback) re-registered every `context.onModify` subscription *after* cancellation, and those closures strongly capture the collector — a cancelled observer that recomputes on every write and yields into a finished continuation for the life of the context. `AccessCollector` now has a sticky cancelled flag checked under the same lock by registration, reset, and `performUpdate`; `reset`'s set arithmetic is a single critical section (a concurrent cancel could previously corrupt the added/no-longer-active diff); the WOT gap-shadow's cancel got the same treatment. Regression test verifies a cancelled observer stops recomputing under a write storm (fails deterministically on the old code).

- **`Observed`/memoize initial emission can no longer arrive out of order (root cause of the known `UpdateStreamTests.testRace` per-1000 flake).** A write landing between dependency registration and the initial emission could emit `v1` (via `performUpdate`) *before* the initial `v0` — and the `last.value` dedup cache then suppressed re-convergence, pinning the consumer on the stale value forever. `updateInitial` now participates in the same `updateLock`/index ordering as `update(with:index:)`: if a newer value already won, the stale initial value is neither emitted nor cached.

- **The `withObservationTracking` gap-detector shadow now also covers synthetic-path dependencies (memoize sentinels, environment/local storage, preferences, the parents relationship).** The shadow `AccessCollector` — the persistent per-(context, path) subscription that closes Apple's one-shot registration gaps (Gaps A/B) — was dispatched only from `Context.willAccessDirect`, i.e. only for real `_State` reads. Synthetic reads inside an `observe()` body registered solely with Apple's one-shot tracking (`willAccessSyntheticPath`; `ModelContext.willAccess` short-circuits on `isInsideMemoizeObserve`), so a synthetic-dependency write landing between one-shot registration windows was dropped and the outer `Observed`/memoize held a stale value until some other tracked dependency changed — consistent with the documented `MemoizeTests` `.withObservationTracking` load flakes. The new `Context.willAccessGapShadow` dispatches the shadow at all four synthetic read sites, subscribing on the key path whose `modifyCallbacks` the write side actually fires (the typed `[_metadata:]`/`[_preference:]` paths for storage/preferences; the untyped sentinel/parents paths for memoize/parents). The synthetic write paths (`didModifyStorage`, `didModifyPreference`, `notifyPreferenceChange`, the memoize sentinel notification drains) also gained the same tier-2 `lockHeldBackgroundCalls` performUpdate-enqueue deferral that real writes get from `Context.transaction`, so the second listener cannot schedule duplicate performUpdates against a just-cleared `hasPendingUpdate` flag.

- **`@ObservedModel`/`ViewAccess` races closed:** the `willAccess` double-registration window (two threads passing the `accesses[path]` nil-check across the deliberate unlock could leak an `onModify` registration that strongly captures the context — now a re-check under the re-taken lock cancels the loser's registration, which also removes a stale-observer re-insert after a root change); unlocked reads of `root` and `suppressObjectWillChange` moved under the lock; `model.context` resolution hoisted out of `updateObserved`'s `lock.withLock` (defense against re-entrant materialization under the non-recursive lock).

- **Undo-system thread-safety:** the per-property undo `baseline` box was read under the context lock but written from restore/post-lock closures with no lock at all — torn value/ARC race on arbitrary `T`; it is now a locked box (leaf-level critical sections, no ordering cycle). Concurrent `undo()`/`redo()` calls could interleave pop/captureReverse/apply and corrupt redo entries — whole operations now serialize on a dedicated recursive `operationLock` (never taken on the writer/`push` path, so no AB-BA with the hierarchy lock). `UndoAvailability` notifications snapshot both flags in one lock acquisition.

- **Smaller races:** `Context.onModify` / `AnyContext.onAnyModification` did their destructed check and callback insert in separate lock acquisitions — teardown in the gap left callbacks that never receive their `finished` signal and pin their captures (now check-and-insert atomically; a post-destruct `onAnyModification` registration receives its terminal `isFinished` call immediately). Production teardown now seals the task registry in the same locked scope that flips the lifetime, so a registration racing teardown is cancelled immediately instead of deferring to `Cancellations.deinit` (the test path already sealed). `AnyContext.parents`/`rootParent` snapshot `weakParents` under `parentsLock` (cross-hierarchy readers could catch a CoW reallocation mid-read). `node.debug()`'s diff emitter swaps its previous-value snapshot in one critical section (garbled-debug-output only).

- **Cross-hierarchy dependency-dictionary and `rootPaths` races closed (the audit's deferred lock-design item).** These only bite when a separately-anchored model is grafted into another hierarchy (`child.lock !== parent.lock`) — the same family as the historical `addParent`/`removeParent` locking, iterative `didModify` walk, and `myModelRef` same-lock-guard fixes. Three holes: `nearestDependencyContext` read each *ancestor*'s `dependencyContexts` with no lock that ancestor's writers hold; `setupModelDependency` wrote `rootParent.dependencyContexts`/`dependencyCache` under only *self*'s hierarchy lock; and `rootPathTree()` read each parent's `children`/`collectionElementPathMakersStore` under only self's lock. Taking the other hierarchy's lock in place would reverse teardown's parent → child lock order (AB-BA deadlock), so instead: the two dependency dictionaries are now guarded by a dedicated per-context leaf lock (`dependenciesLock`, the `parentsLock` pattern — the stores are private and every access, own- or cross-hierarchy, goes through leaf-locked accessors; writers additionally keep the hierarchy lock they already held, and check-then-insert is atomic under the leaf lock so racing grafted writers can't double-link a dep context), and `rootPathTree()` now walks upward one lock at a time (each parent's snapshot taken under that parent's own lock, released before the next hop — `didModify`'s iterative-walk precedent), which also moves element-path-maker key-path construction outside every context lock. *Mutual* grafting (a parent-graph cycle) remains structurally unsupported — `rootParent`/ancestor walks would never terminate — and teardown deliberately does not defend against its theoretical teardown-vs-teardown AB-BA; this is now documented at `removeParent`.

- **`TestAccess._noteActivity` is now re-entrancy-safe (pre-existing crash, no library behavior change).** Its evaluation loop runs `expect`/`settle` predicates under the recursive `TestAccess` lock while doing positional `remove(at:)` on `_pendingExpects` — but a predicate *read* can synchronously re-enter `_noteActivity` on the same thread (reading a dirty memoized value on the AccessCollector path runs `entry.onUpdate` inline, whose sentinel notification fires a `registerReadOnlyPathWake` wake), and the inner call's removals left the outer loop's saved indices stale: `Fatal error: Index out of range`, or a silent wrong-entry removal. Reproduced on the unmodified library with the new `SyntheticPathGapShadowTests` stress. A same-thread re-entrancy guard now absorbs the inner call and reruns the full evaluation pass, so the inner activity's effects are still evaluated exactly once.

- **`SettleBudgetCapStarvationTests` control test no longer flakes under the `macOS (TSan)` CI job.** `normalDeferentialSettleResolvesOnQuietWindowAndCancelsBackstop` armed its budget backstop at a **fixed** 5 s from *registration* time but drove the manual tick with `DispatchTime.now()` at *tick* time — under TSan on a saturated runner the registration→tick gap measured > 5 s, so the backstop deadline was legitimately reached and both entries fired (`fired == 2`; red on `main`'s first TSan run as well). The budget and the suite's local pending-poll window now scale with `SWIFT_MODEL_TIMEOUT_SCALE` — the same treatment the TSan job's first runs applied to the three `ReactiveWaitInfrastructureTests` fixed constants (see the CI entry under *Added*).

- **Test-infrastructure races (no library behavior change):** `TestAccess._lastActivityNs` is now read under the lock by the executor-drive fixpoint loop (was the dominant TSan noise: 18 of 25 warnings); `_resolveUnmetPredicatesAtFixpoint` re-checks driver cancellation *inside* the `_pendingExpects` lock, closing the TOCTOU where a stale driver could fail the *next* `expect` as `.timeout`; the global-quiescence lookback comment was corrected — the 1000 s constant is load-bearing (it caps `sinceActivityNs`, so it must stay far above every grace window; the "1 s" the old comment described would close the fail-gate permanently); GTS timer deadlines use `UInt64` arithmetic (the old `Int(delayNs)` conversion trapped for delays > ~2.1 s on 32-bit-`Int` platforms); `TaskCancellable`'s `_hasStartedRunningBox` install is lock-ordered against concurrent readers and its safety comment stated the wrong polarity; `scheduleAfter`'s doc no longer overpromises that cancel prevents an in-flight callback (all in-tree consumers carry once-guards).

### Added

- **CI: `macOS (TSan)` job — a ThreadSanitizer gate over the full parallel suite.** Runs `swift test --parallel --sanitize=thread` (`SWIFT_MODEL_TIMEOUT_SCALE=6` — TSan slows execution 5–15×) and fails on **any** `WARNING: ThreadSanitizer` in the log, printing the full reports (TSan does not fail the exit code by itself, so a log scan is the gate). Skips only the documented-unsupported Observable-interop test (`testObservedStreamWithModelAccessingObservable`), which races by design in its own test code. The suite has been TSan-clean since the concurrency-audit fixes above, so any report is a regression — this is the guard that keeps it that way. The job's first runs immediately caught three `ReactiveWaitInfrastructureTests` meta-tests using **fixed** wall-clock constants that TSan-grade slowdown exceeds — `withTestTimeout_cancelsBodyThroughWaitPrimitive`'s 5 s cancel-propagation margin, and `awaitPredicate_resolvesOnActivity` / `_resolvesOnCancellation`'s raw 5 s `awaitPredicate` deadlines, which race the test's own main task getting a post-`Task.sleep` cooperative-pool slot (measured > 5 s under TSan + parallel saturation). All three now scale with `SWIFT_MODEL_TIMEOUT_SCALE`, the same treatment as the 411ce44 cancel→resume bounds. The infrastructure itself was verified sound (`_awaitPending`'s initial evaluation, registration, and cancel-check are one lock scope — no missed wakeup).

### Changed

- **Removed the write-only `_PendingStackBox.latest` thread-local (internal cleanup, follow-up to 1.0.8's stale-`latest` fix).** Since that fix removed `_threadLocalStoreOrLatest`'s read path, `latest` was only ever written (`_threadLocalStoreAndPop` set it; `_threadLocalStoreFirst` and thread exit cleared it) — never read — and uselessly retained the last-constructed model's pre-anchor `Context.Reference` per thread until the next construction or thread exit. The property and its writes/clears are gone. No macro-emission change: the macro-called `_threadLocalStore*` entry points keep their names and signatures (the "OrLatest" name is baked into expanded client code; its doc comment records the history).

- **Test-suite hardening only — no library change.** Two `.modelTesting` tests that flaked exclusively under `macOS (parallel)` CI saturation (and full-suite parallel `swift test` under load), while passing serially, on Linux, and in isolation, are now load-independent:
  - `ChildActivationTaskTests.childTasksCompleteBeforeTeardown` — the child `node.task`'s async work moved from an off-executor `ImmediateClock.sleep` to an on-executor `Task.yield` chain (the validated `DrainItem`/`settleIsLoadIndependentAcrossChildTasks` shape). The off-executor sleep was invisible to the executor-drive's inactivity watchdog, so under saturation the test's wall-clock drifted past the `.modelTesting` trait cap (~103 s on a constrained CI runner vs. the 90 s scaled cap). On-executor suspensions keep progress visible to the watchdog, so a slow-but-progressing run never trips the cap. The unkeyed-task-vs-`checkExhaustion` teardown race under test is unchanged (`expect`, not `settle`, preserves the tight teardown window).
  - `ClockTests` is now `.serialized` so its unbounded `ImmediateClock` timer producer (`testImmediateClock`) no longer runs concurrently with the registration-sensitive `testClockStepByStep` and starves it. No semantic change to either test.

- **CI hardening (Linux only) — no library change.** The `Linux (parallel)` job intermittently failed even though the build compiled and every test passed (`Test run with 764 tests … passed`, yet exit non-zero). Root cause is an upstream toolchain artifact: on Linux, swift-syntax's compiler-plugin message handler logs `Internal Error: DecodingError … Corrupted JSON … unexpected end of file` during macro expansion (a truncated/EOF frame on the compiler ↔ macro-plugin IPC pipe). It is emitted on essentially every Linux build — present in passing runs too (the serial job logs dozens and exits 0) — but occasionally surfaces as a non-zero `swift test` exit. macOS is unaffected (different plugin host; zero occurrences). Linux CI now runs through `scripts/ci-test`, which treats "build compiled + test run passed + zero real failures" as success and still fails hard on any genuine test/build failure (it does not retry or mask real failures). Nothing in the library or the `@Model` macro plugin changed.

---

## [1.0.8] — Cross-construction init-accessor state bleed fix; `pendingActivation` activation race fix

### Fixed

- **Constructing a `@Model` no longer overwrites a *prior* live instance's state via a stale thread-local.** A middle property's init-accessor (`_threadLocalStoreOrLatest`) used to write directly into `pendingStack.latest` whenever that was set, to support "phase-2" setter writes within a user-written init. But `latest` is a thread-local that PERSISTS across constructions and is cleared only by the index-0 property's `_threadLocalStoreFirst`. When the index-0 *tracked* property has no default and is assigned in the init body — which is exactly what happens when the declared-first stored property is a `let` (excluded from tracking), leaving the first tracked `var` to be set in the body — that clear never fires. A *fresh* construction's middle init-accessors then found a stale `latest` pointing at a PRIOR, still-live instance and wrote their birth values (e.g. an optional `@Model` child reset to `nil`) straight into it, with **no observable setter call** — silently resetting an existing live model's state the moment a sibling of the same type was constructed on the same thread. A middle init-accessor's value always belongs to the instance being constructed, so it now **always stacks**; the write-to-`latest` branch was unreachable for every model shape in the test suite. This is a deterministic positional bug, not a data race — see the fully-synchronous `ThreadLocalLatestBleedTests` (RED before, green after). It surfaced in the field as a live model's optional `@Model` child silently becoming `nil` when an identified-collection sibling was inserted during concurrent activity.

- **`Context.onActivate()` no longer data-races on `pendingActivation` under concurrent activation.** When two unsynchronized writers mutate the same identified-collection property concurrently (the field "two RMW writers" pattern), each `_performCollectionSet` runs its `structuralChange` re-activation loop (`element.activate()` → `onActivate()`) **outside** the `stateTransaction` lock. Two such loops calling `onActivate()` on the same child context then raced on the unsynchronized `pendingActivation` `var` — one writing `nil` while another read/called it — surfaced directly by ThreadSanitizer (`swift test --sanitize=thread`). The activation closure is now read-and-niled **under the hierarchy lock** and consumed only by the single caller that wins the atomic anchored→active transition in `super.onActivate()` (losers never touch it). Locking-discipline change only — single-threaded behaviour is unchanged (the value was always consumed exactly once by the first activation). Regression coverage in `ContainerReanchorResetTests` (run under TSan to exercise the race).

### Tests

- **`ReactiveWaitInfrastructureTests`'s cancel→resume bounds now scale with `SWIFT_MODEL_TIMEOUT_SCALE`.** The three "a cancelled wait resumes within N seconds" hang-detector assertions used raw nanosecond literals (`2_000_000_000` / `5_000_000_000`) that — unlike every other test-infra wall-clock budget — did **not** multiply by `ModelTestingTraitOptions.timeoutScale`. Under Linux-parallel CI saturation the cancel→resume measured 2.0–3.3 s, tipping the raw 2 s bounds over and failing `backgroundCallQueue_waitUntilIdle_cancellable` / `backgroundCallQueue_waitForCurrentItems_cancellable` — a load flake, not a real hang. The bounds now scale (CI runs `×3`), so a saturated runner has headroom while a genuine cancellation hang still exceeds the scaled budget. Test-only.

## [1.0.7] — `memoize` first-access lock-order deadlock fix

### Fixed

- **`memoize`'s first-access setup no longer deadlocks against a concurrent property write under `.modelTesting`.** A direct sibling of the 1.0.6 `reduceHierarchy` fix, on the path that fix did not cover. `memoize`'s first-access block took the context (hierarchy) lock — `context.lock { … }` — and only then, through the nested `Context.transaction`, the `TestAccess` write lock (`acquireWriteLock()`), i.e. **context → TestAccess**. That inverts the **TestAccess → context** order every writer uses (`Context._modify` / `Context.transaction` acquire `acquireWriteLock()` *before* `lock.lock()`), so a thread doing a first-access `memoize` (holding the context lock, awaiting the `TestAccess` lock) racing a writer (holding the `TestAccess` lock, awaiting the context lock) was a genuine AB-BA deadlock — observed as `settle()`/`expect()` hanging (never reaching a fixpoint) when one model activates and reads a memoized value while another writes a property, both on the concurrent drive. It was captured live with `sample` on a hung test host: a model activation whose `onActivate` read a memoized child value while drain-executor model tasks ran writes. `memoize` now acquires the `TestAccess` write lock **before** the context lock, matching the canonical order; both locks are recursive, so the nested `Context.transaction` re-enters harmlessly. Locking-discipline change only — no behavior change, and a no-op outside `.modelTesting` (`ModelAccess.acquireWriteLock()` is a no-op in production).

---

## [1.0.6] — Single-`@Model`-child same-`id` continuity; `reduceHierarchy` lock-order deadlock fix

### Fixed

- **A hierarchy traversal that registers parent-relationship observation no longer deadlocks against a concurrent property write under `.modelTesting`.** `AnyContext.reduce` — the core of `reduceHierarchy`/`mapHierarchy`, and the path every `@EnvironmentStorage` read walks to resolve a value up the ancestor chain — acquired the `TestAccess` lock (via `willAccessParents()` → `TestAccess.willAccess` → `registerReadOnlyPathWake`) **while already holding the context (hierarchy) lock**, because the registration ran inside `lock(observedParents)`. That inverts the `TestAccess.lock → context.lock` order every writer uses (`Context._modify` / `Context.transaction` call `acquireWriteLock()` *before* `lock.lock()`), so a writer holding the `TestAccess` lock and waiting on the context lock, racing a traversal holding the context lock and waiting on the `TestAccess` lock, was a genuine AB-BA deadlock — observed as `settle()`/`expect()` hanging (never reaching a fixpoint) when one model activates and reads an environment value while another writes a property, both on the concurrent drive. `willAccessParents()` is now hoisted out of the context lock, so the registration runs on the same `TestAccess → context` order as every writer; the parents list itself is still read under the lock. (The sibling storage/preference traversals already registered observation outside the lock.) Locking-discipline change only — no behavior change, and a no-op outside `.modelTesting`.

### Changed

- **Assigning a new instance to a single `@Model` child property is now consistent with collections and optionals: a same-`id` assignment continues the existing live child instead of replacing it.** Previously `model.child = NewChild(...)` always replaced (tore the old child down, anchored the new one) even when the new instance reused the existing child's Identifiable `id`, while `[Model]` and `Model?` properties treated a same-`id` assignment as *continuity* (the existing live child is kept, the new instance's state ignored). All child shapes now follow one rule: **`.id` is identity — to change a child you mutate it; assigning a fresh instance that reuses an existing `id` continues that child, and only a *different* `id` is a replacement.** This only affects `@Model` types that declare an explicit, reusable `id`; for a default-`id` model `.id == modelID`, so every distinct instance still replaces exactly as before. To intentionally swap in different state under the same domain key, either mutate the existing child or give the new instance a distinct `id`.

---

## [1.0.5] — Same-`id` child-replace anchoring fix; `Model.modelID` + `settle`/`expect` runaway-source diagnostic

### Fixed

- **Replacing an optional `@Model` child (or any non-collection `ModelContainer`-typed property) with a new instance that reuses the existing child's explicit Identifiable `id` no longer leaves the new child unanchored.** The `ModelContainer` write path had a fast path — `if containerIsSame(newValue, container) { container = newValue; return }` — that, when the structure looked unchanged by `.id`, stored the assigned value *raw* and skipped `updateContext`. That is correct only when the assigned value is the already-anchored live child; for a *fresh* instance sharing an existing domain `id` (the case a `@Model` with an explicit, reusable `id` makes reachable) it stored a pre-anchor value with **no context** — the child silently dropped out of the hierarchy: no observation, no tasks, no `onActivate`, and reads returned its detached state. A SwiftUI view bound to such a child rendered its birth state and never updated. The fast path is removed; the path now always reconciles, so a same-`id` assignment reuses the existing child's context (continuity, matching the `[Model]` collection write path) and the child stays live. Genuine no-op write-backs stay cheap via the per-element `findOrTrackChild` fast path. Only same-`id` replacement was affected — different-`id` replacement and `nil`→value already anchored correctly.

### Added

- **`public var Model.modelID: ModelID` — the model's stable, per-instance identity.** Distinct from `id`: `id` is the `Identifiable` conformance and may be a *domain* value when a model declares its own `id` (e.g. a key reused by different instances over time), whereas `modelID` identifies *this specific instance*, is stable for its lifetime (assigned at construction, before anchoring, and carried into the live context), and is never reused. It is the reliable way to tell whether two model values refer to the same live instance; for a model without an explicit `id`, `modelID` and `id` are identical.

- **DEBUG diagnostic for duplicate ids in a model collection.** Assigning a `[Model]` (or `IdentifiedArray`-style) collection in which two *distinct* instances share an Identifiable `id` now emits a `reportIssue` in DEBUG, mirroring SwiftUI's `ForEach` duplicate-id warning. Such elements are conflated onto a single child context (the duplicate resolves to the first's context and its state is lost), which previously failed silently. The check is keyed by `modelID`, so the *same* instance appearing more than once — legitimate model sharing — does not warn; only distinct instances colliding on one `id` are flagged.

- **`settle()`/`expect()` now name the runaway source when a model never reaches a fixpoint.** Under the executor-drain (1.0.4), a reactive cascade that never converges — a `node.forEach(Observed { … })` / `node.onChange` whose source emits a non-`isSame` value each evaluation, or that sits in a feedback loop (a write that re-triggers it) — makes `settle()` correctly time out with "model never reached a fixpoint." Previously the diagnostic listed *every* active registration, so the actual offender was hidden. Now the drive counts per-call-site reactive-body deliveries; on a timeout it prepends a callout naming the registration that fired far more than a one-shot **and was still firing at the timeout** ("⚠️ likely runaway: `Model: \"…\" @ File.swift:NN` fired 4,812× and was still firing…"), with the fix guidance (make the emitted value `isSame`/`Equatable`-stable, or break the cycle). Counting is gated through `ModelAccess` so it is a no-op (zero cost) outside `.modelTesting`. Diagnostic-only — no behavior change.

### Tests

- **`FrozenChildObservationTests`** — characterises the live-vs-frozen observation contract behind the "sub-view stuck at a child's birth state" symptom: a child read out of a live parent is itself live and tracks mutations, whereas a frozen copy (same `modelID`, no context) silently does not participate in `withObservationTracking` (the iOS 17+ registrar path SwiftUI drives invalidation through) — so a non-live value must never reach an `@ObservedModel`. Also covers reading per-instance identity via the public `modelID` when an explicit domain `id` shadows `Identifiable.id`.

---

## [1.0.4] — `node.memoize` produce-per-access fix + executor-drain test determinism

### Fixed

- **`node.memoize` no longer degrades to recompute-per-access once a dependency changes — the produce-per-access thrash that blocked adopters from upgrading past 1.0.2.** Two defects compounded into "every read runs `produce()`": (1) a value-changing dependency write left the cache entry permanently dirty, because the coalesced `performUpdate` *preserved* the dirty flag when storing a recomputed value (it couldn't tell "the mutation this recompute already incorporates" from "a concurrent mutation during produce") — so after one write, every subsequent access found the entry dirty and recomputed inline forever, even on a fully idle machine; (2) while the async revalidation task lagged (saturated cooperative pool), each dirty read recomputed inline *and threw the result away*, so N accesses in the starvation window cost N produces instead of 1. The fix replaces the `isDirty` boolean with monotonic `dirtyVersion`/`cleanVersion` counters: a recompute captures `dirtyVersion` before running `produce()` and advances `cleanVersion` to exactly that value when it commits — so the dependency changes the recompute incorporated are cleared, while a change arriving *during* `produce()` (which bumps `dirtyVersion` further) correctly keeps the entry dirty. A dirty read now also writes its fresh value back into the cache (silently on the `withObservationTracking` path — the already-scheduled `performUpdate` remains the sole notifier and dedups against the last *notified* value, so a read never fires observer notifications), so subsequent accesses in a starvation window hit the cache. Net effect: produce-count is now O(1) per dependency change regardless of access count or pool load, on both the `withObservationTracking` and `AccessCollector` paths, for single and chained memoizes. (Adopters pinned to `exact: "1.0.2"` solely to avoid this can move to the normal `from:` requirement once this ships.)

- **Reading a memoized property inside `withUntrackedModelReads { }` now returns through the same cached fast path as a tracked read** instead of being materially slower. With the produce-per-access thrash fixed (above), an untracked cached memoize access is now ~0.9× the cost of a tracked one (it skips the observation dispatch), rather than the ~6× *slower* adopters measured on 1.0.3 — that figure was the discarded-recompute cost, not a pure access-path cost.

### Changed

- **`.modelTesting`'s wait verbs (`settle`/`expect`/`waitUntil`) now resolve on a load-independent executor-drain fixpoint by default, instead of a wall-clock budget.** Model tasks run on a per-test `TaskExecutor`, and a wait resolves when that executor (plus the per-test background + main-registrar observation queues) is quiescent — a non-starvable signal — rather than after a `.deferential`/`.background`-QoS quiet-window that macOS starves under parallel/CI load. This cures the false `settle() timed out: model still has active tasks` failures (empty active-task list) and is dramatically less flaky under `--parallel` (on a contended dev machine the per-100-run distinct-flaky-test population dropped from ~63 to a small clock-bound remnant), while also running the serial suite ~2.6× faster (fixpoint resolution vs. waiting out debounce windows). Unconditional wherever it can run — macOS 15+ / iOS 18+ / Linux-Swift-6 (custom task executors need the Swift 6 runtime); there is no opt-out flag. The wall-clock path survives only as the automatic fallback for test hosts that can't run the drive (pre-macOS-15 / pre-iOS-18 hosts and simulators, older Swift, WASM), selected by availability — not a toggle. The previously-noted clock-driven flake tail is now resolved by two mechanisms: (1) a **global-quiescence fail-gate** — a still-unmet `expect` is failed only when the *whole process* is executor-quiescent, not just when the one test looks idle, so work parked mid-`clock.sleep` (a child activation task, an immediate-clock tick) no longer trips a premature fixpoint while the run is busy (the gate's process-wide counter is a lock-free Swift 6 `Atomic`); and (2) for tests that step a `TestClock` explicitly, an `await settle()` after `withAnchor` and between `advance` calls, which parks the timer (registering its next deadline) before each advance — a TestClock registration-ordering property, fixed test-side rather than fought in the framework. See `Docs/test-determinism-executor-drain.md`.

- **`node.memoize` cache-hit fast path no longer allocates per access.** The `forceNextBox` (`LockIsolated`) and `didModifyCallback` closure are now built only on the first access that sets up tracking, not on every call — they were pure waste on the common cache-hit path, which discarded them.

### Added

- **Memoize regression coverage.** `SwiftModelTests.MemoizeThrashTests` (in the regular CI suite) asserts produce-count stays O(1) after a dependency write and under *deterministic* cooperative-pool starvation (the revalidation queue is blocked on a gate, not left to machine load) — for tracked and untracked access, single and chained memoizes. `SwiftModelBenchmarkTests.MemoizeAccessBenchmarks` adds the on-demand cost benchmark (cached untracked vs tracked access, interleaved-median ratio) plus produce-count under genuine cooperative-pool saturation; like the other benchmark suites it is excluded from CI (run via `swift test --filter SwiftModelBenchmarkTests.MemoizeAccessBenchmarks`).

---

## [1.0.3] — Read-path performance: `withUntrackedModelReads`, striped observer-KP cache, `@inlinable` hot path

### Added

- **`withUntrackedModelReads { }` — public untracked/bulk-read scope.** Reads of `@Model` properties (and memoize/environment/preference values) inside the scope register no observation dependencies anywhere: no `ObservationRegistrar.access`, no `ModelAccess.willAccess` dispatch (view tracking / `ModelTester` / `Observed`), and no access stamping of returned child models. Reads reduce to a lock-protected raw state read — they still route through the context lock, so scanning while other threads write stays memory-safe (unlike the internal `forceDirectAccess` mechanism, which bypasses the lock and stays internal). Intended for O(N) traversals over live models on hot paths — hit-testing, snapping, validation passes — where per-read observation overhead dominates and the caller doesn't want a dependency on every visited property. Writes inside the scope notify normally. Framework-driven dependency collection is immune: `update()` (the engine under `node.memoize` and `Observed`) clears the flag around its `access()` evaluations, so a memoize set up inside an untracked scope still tracks its own dependencies. In the Release read-path benchmark an untracked read costs ~half a tracked read, and the n=120 two-property scan drops ~1.7x; a pre-extracted value snapshot remains far cheaper still for repeated scans (see the new *Performance* documentation article).

- **Read-path + scan benchmarks.** `SwiftModelBenchmarks` (Release executable) gains sections *2b. Read path* (raw vs tracked {no listener, inside `withObservationTracking`} vs untracked), *2c. O(N) scan over live child models* (n=120, the client workload that motivated the untracked API), and *2d. Parallel tracked reads* (8-thread contention probe for process-global serialization points in the read path). `SwiftModelBenchmarkTests.ReadPathBenchmarks` adds ratio-asserting micro-benchmarks (min-of-rounds; asserts untracked beats tracked and raw beats untracked — ratios, not absolute times, for machine stability) including `@testable`-only scenarios (registrar disabled, stamped propagating access).

- **Performance documentation article** (`Documentation.docc/Performance.md`): what a tracked read pays, why the cost is real in Release builds (key-path projection, registrar internals, locks, and cross-module generic dispatch all ship `-O` regardless of the app's build configuration), the ~10–30x `-Onone` inflation to watch for when profiling Debug builds, and when to reach for `withUntrackedModelReads` vs `node.memoize` vs value snapshots.

### Changed

- **The hot read chain is now `@inlinable` — reads specialize and inline into client modules.** Macro-generated accessors compile in the *client's* module, so every tracked read previously crossed the module boundary through unspecialized generic entry points (runtime metadata, witness tables, coroutine shells). The generic `<T>` read subscript, the `Context` state subscript, and `withUntrackedModelReads` are now `@inlinable`, with a minimal `@usableFromInline` cascade (~17 annotations) over the members they touch; only `willAccessDirect` (the registrar machinery) remains an outlined call. Measured (Release, M-series, min of 3): tracked read 774 → 571 ns/op (−26%), untracked read 469 → 283 ns/op (−40%), n=120 scan 192 → 142 µs tracked / 116 → 72 µs untracked. The `@usableFromInline` members remain `internal` — not nameable from client source, gaining linkage visibility only — and a source-distributed package carries no ABI-stability constraint, so the residual cost is encapsulation discipline on the annotated members (compile-time enforced). A new in-module probe (benchmark section *2e*) tracks the remaining gap to the whole-module-optimization ceiling (~508 ns tracked / ~228 ns untracked).

- **Observer-KP resolution no longer serializes every tracked read/write on one process-global lock, and no longer runs a dynamic cast per access.** `Context.willAccessDirect` / `invokeDidModifyDirect` resolved their registrar observer key path through a single `NSLock`-guarded cache keyed by `(contextID, statePath.hashValue)`, whose lookup also performed an `as?` dynamic cast — a `swift_dynamicCast` on the hottest path in the library (the same Linux runtime-cast failure family worked around in 7a59f42, a847c79, and 9d87bd3). A new identity-keyed first level (`_stateObserverKP`) keys by `ObjectIdentifier` of the key-path object (macro-generated accessors pass key-path literals, which the runtime interns per call site) under 1-of-16 striped locks, and resolves hits with `unsafeDowncast` — sound because each entry retains its key-path object (no ABA on address reuse) and the key-path object determines the state type. Misses fall back to the structural `hashValue`-keyed cache, so appended/dynamically-built key paths still canonicalize to the same observer KP; stripes self-clear at capacity (no unbounded growth for generic `@Model` types whose key-path literals can't be interned). Measured (Release, M-series, min of 3): 8-thread concurrent reads of distinct models improve ~35% (≈7.4 → ≈4.8 μs/op under full 8-way contention, see the new *2d. Parallel tracked reads* benchmark); single-threaded reads are unchanged within run-to-run noise (≈0.85–1.0 μs/op before and after — the structural hash of a simple stored-property key path was *not* a measurable share of single-threaded read cost).

---

## [1.0.2] — Linux `SIGSEGV` workaround + `settle()` budget-cap enforcement

### Fixed

- **Intermittent Linux `SIGSEGV` in `ContainerVisitor` state dispatch.** `ContainerVisitor._dispatchStatePath` ran `modelVisitor as? any _ModelStateVisitor` on every `_ModelState`-level visit, purely to detect the lone `InstallUndoVisitor` conformer. That runtime existential check routes through `swift_conformsToProtocol`, which intermittently null-dereferenced inside `libswiftCore` (`swift_conformsToProtocolMaybeInstantiateSuperclasses`) on the `Linux (serial)` CI job when the conformance cache raced first-time instantiation — the same Linux runtime-cast failure family already worked around in 7a59f42 and a847c79. The cast is replaced with witness-table dispatch on `ModelVisitor`: a `_isModelStateVisitor` discriminator (default `false`) and a `_visitModelStatePath` requirement (default no-op). Dispatch now goes directly off the `V` conformance record `ContainerVisitor` already holds — no `swift_conformsToProtocol`, no `swift_dynamicCast`, and cheaper than the per-property conformance scan it replaces. `InstallUndoVisitor` opts in via `_isModelStateVisitor`; the now-unused internal `_ModelStateVisitor` protocol is removed. Behaviour-identical.

- **In-test `settle()` now enforces its total-budget cap under `.background` starvation.** `settle()` arms its quiet-window deadline with `.deferential` priority, whose `GlobalTickScheduler` callback hops to `DispatchQueue.global(qos: .background)` before running — and the settle total-budget cap (`pastBudget`) lives *inside* that callback. On a saturated CI host the `.background` slot may never get scheduled within the budget, so the cap never tripped: `settle()` instead unblocked ~30 s later at the `.modelTesting` trait wall-clock cap, surfacing a misleading `settle() timed out: model still has active tasks.` against an empty active-task list. Debounced `.deferential` entries now arm a *second* scheduler entry at the fixed total-budget deadline with `.responsive` priority, which runs inline on the timer's `.userInitiated` queue and is never starved by `.background`, so the cap always trips on time regardless of pool load. Whichever entry fires first resolves the pending wait; the other becomes a no-op. `.predicate` and cleanup-settle entries were already `.responsive` and are unaffected.

### Internal

- **`GlobalTickScheduler` is now injectable into `TestAccess`** (defaulting to `.shared`, threaded through `ModelTester.init`) and `_drivenTick` gains a `fireDeferential:` flag that can hold expired `.deferential` entries pending while firing `.responsive` ones inline. This lets `SettleBudgetCapStarvationTests` model an infinitely-starved `.background` slot with a per-test manual scheduler — no real GCD timer and no process-global `.background` queue — making the budget-cap regression coverage deterministic and fully parallel-safe. Production and all existing tests keep using `.shared` unchanged; the change is purely additive.

---

## [1.0.1] — Packaging fix: stable `swift-dependencies` pin

### Fixed

- **`swift-dependencies` is now referenced by a version requirement (`from: "1.13.0"`) instead of `branch: "main"`.** Depending on it by branch made `swift-model` itself an *unstable-version* package, so any downstream project that required `swift-model` by a stable version (e.g. `from: "1.0.0"`) failed to resolve with:

  ```
  'swift-model' is required using a stable-version but 'swift-model'
  depends on an unstable-version package 'swift-dependencies'
  ```

  swift-dependencies 1.13.0 ships the trait-aware manifest the branch pin was waiting for, so the dependency can now point at a tagged release. The `#if swift(>=6.3)` gate around the `traits: ["Foundation", "Clocks"]` override is retained: 1.13.0 still ships the `Package@swift-6.0.swift` shadow manifest (no traits), which SE-0152 selects on toolchains < 6.3, where a `traits:` override would be a hard error. No source or API changes.

---

## [1.0.0] — `@Model` Layout Redesign, Performance Overhaul + API Cleanup

### Changed

- **`@Model` generated code restructured** — tracked `var` properties are now stored in a nested `_State` struct inside the macro expansion rather than as individual backing fields directly on the value type. The model struct itself stores only `_$modelAccess` (8 bytes) and `_$modelSource` (8 bytes).

- **`@Model` no longer synthesises an `Observable` conformance** — the generated `extension MyModel: Observation.Observable { … }` block is removed. Observation tracking for SwiftUI and `TestAccess` is handled internally through typed key paths without requiring `Observable` conformance. Explicit `Observable` conformance on `@Model` types is now redundant.

- **`ContainerVisitor<State>` → `ContainerVisitor<V: ModelVisitor>`** — the generic parameter is now the concrete visitor type rather than the raw state type. `@ModelContainer`-generated `visit(with:)` bodies are updated automatically. Any hand-written `visit(with:)` that spells out `ContainerVisitor<…>` by type-parameter name must be updated; call sites of `visitStatically` / `visitDynamically` are otherwise unchanged.

- **Custom `@Model` inits must use `self.property = value`** — the init-accessor storage layout has no underscore-prefixed backing fields. The old `_property = value` pattern no longer compiles; all properties in user-written initialisers must be assigned through `self.property =`.

- **`debug(_:)` / `debug(_:_:)` moved from `Model` to `ModelNode`** — the closure-form and no-closure-form model-level debug entry points now live on `ModelNode`, matching their doc comments (which always said `node.debug(…)`) and the placement of all other `node.*` methods (`memoize`, `transaction`, `trackUndo`, etc.). Call sites from inside a model body continue to read `node.debug(…)` as before. External callers that were inadvertently relying on the misplaced `Model.debug` need to thread through `.node`: `model.debug(…)` → `model.node.debug(…)`. `withDebug(_:)` (the modifier form on `Model`) is unchanged.

### Added

- **`MutableCollection` of `Model` or `ModelContainer` elements handled automatically** — any `var` property whose type is a `MutableCollection` with `Model & Identifiable & Sendable` elements (e.g. a custom sorted-array type) is now traversed and activated by the framework without requiring an explicit `ModelContainer` conformance on the collection type. The same applies to collections of `ModelContainer & Identifiable` elements.

- **Benchmark target** — new `SwiftModelBenchmarks` executable target (`scripts/benchmark`) covers activation, property reads/writes, hierarchy update, event dispatch, and `reduceHierarchy`. Used to track and validate performance improvements.

- **Reactive single-await test primitives** — `expect { }`, `require(_:)`, and `settle()` now suspend on a single `withCheckedContinuation` and wake reactively on model writes / `node.send(...)` events / `TestProbe` calls. Internally a per-`TestAccess` queue of pending entries (`_pendingExpects`) is iterated under `TestAccess.lock` on every `_noteActivity()` — predicates that pass have their continuations resumed outside the lock. Replaces the prior park-and-loop scheme that retried predicates on a timer. Deadline cancellation is delegated to `GlobalTickScheduler` (below) so the cooperative pool can't starve it. The visible test API is unchanged; the change shows up as significantly faster `await expect` / `await settle` (no fixed polling interval) and as cleaner stack traces (a single suspension instead of nested timer loops).

- **`GlobalTickScheduler`** (internal) — a process-wide GCD-backed deadline scheduler shared by every per-test `TestAccess`. Deadlines for `expect` / `require` / `settle` and the per-test wall-clock cap (`.modelTesting`'s 30 s trait timeout) are registered with the scheduler; it fires from GCD's thread pool, so the cooperative pool can be fully saturated with parallel-test work and the deadline still arrives on time. Hangs in the cooperative pool now surface as a deterministic `[TRAIT timeout]` failure rather than as wedged tests.

  The scheduler uses a **one-shot timer source** armed to the soonest pending deadline (re-armed after each fire). No periodic ticker, no idle CPU cost. The timer itself runs at `.userInitiated` so deadlines surface promptly under load.

  Each scheduled entry carries a **`CallbackPriority`** (`.responsive` or `.deferential`). Responsive callbacks run inline on the timer's `.userInitiated` queue — used for failure-case timeouts and polling, where firing close to the requested deadline is the contract. Deferential callbacks hop to `DispatchQueue.global(qos: .background)` before executing — used by **in-test settle's quiet-window check** so suspended cooperative-pool Tasks (which run at `.medium`) get CPU before the check, closing the race where a cascade write lands just after settle's nominal deadline. Cleanup settle uses `.responsive` because `cancelAllRecursively` has already torn down the active tasks and the 200 ms cleanup window absorbs cancel-handler writes naturally; deferring would stall every test's teardown behind the `.background` queue.

  No load-aware multipliers or scaling — adaptation under contention lives entirely in the OS scheduler's QoS prioritisation. Set `SWIFT_MODEL_GTS_TRACE=1` to write per-event diagnostic logs to `/tmp/swift-model-{gts,settle}-trace.log`.

- **`BackgroundCallQueue.onIdle(_:)`** (internal) — a one-shot idle observer. Registering a callback either fires it inline if the queue is currently empty, or arms it to fire the next time the drain runs through and finds the queue empty. Used by `awaitSettled` to compose "no model writes for the quiet window AND `backgroundCall` is fully idle" without a polling loop — important for catching silent memoize recomputes whose `isSame`-true updates skip the `didModify` notification path.

- **`waitUntil(_:)` polling helper** — `Tests/SwiftModelTests/Utilities.swift`. Explicit-polling escape hatch for framework-internal lifecycle tests whose predicates read off-model state (`TestResult` / `LockIsolated` counters mutated from `forEach` callbacks). Not for user tests — `expect` / `require` / `settle` should cover those — but documented in `CLAUDE.md` so the distinction is clear.

- **Per-test wall-clock cap on `@Test(.modelTesting)`** — every `.modelTesting` test now races against a 30 s `GlobalTickScheduler` timer. Hitting it surfaces as `[TRAIT timeout]` and cancels the body task; wait primitives use `withTaskCancellationHandler` to resume parked continuations, so the body unwinds rather than wedging the test runner. Override per-process via the `SWIFT_MODEL_TEST_TIMEOUT` env var (seconds, float).

### Performance

- **`@Model` struct size is now 16 bytes + `let` fields** — tracked `var` properties live in a `_State` struct inside the reference-counted context and no longer contribute to the value-type size. Only `let` properties remain as direct stored fields.

- **Lazy child context creation** — `Context<M>` instances for child models are allocated only on first access. Models with many rarely-reached children pay no upfront cost.

- **Cached key-path → registrar path mapping** — per-property `ObservationRegistrar` key paths are cached after first use, eliminating a per-read heap allocation that dominated property-read cost (~1,910 ns → ~730 ns, ~2.5× faster reads).

- **Shared observation registrar** — all models rooted at the same anchor share a single `RegistrarBox`, reducing per-model allocation and `withObservationTracking` overhead.

- **Reduced lock contention** — `AnyContext.parentsLock` decouples the parents-path lock from the main context lock, reducing contention in read-heavy hierarchies.

- **Cursor-based `ModelContainer` updates** — `ContainerCursor` is now a `struct`; `shouldSkipElement` lets the traversal short-circuit unchanged children, avoiding unnecessary context-lookup work on large stable collections.

- **Lazy dependency capture** — child contexts that have no dependency overrides no longer copy the parent's dependency stack, saving allocations in the common case.

- **Faster `reduceHierarchy` and event dispatch** — internal iteration no longer boxes each step through an existential; ~30–40% faster for wide hierarchies.

- **Lazy main-channel `ObservationRegistrar` allocation** — `RegistrarPair` now allocates its `background` registrar eagerly (every observation-enabled tree uses it) but the `main` registrar lazily on first main-channel use. Trees that never reach the main channel — every model tree on Linux/Android/WASM, plus opt-out trees on Apple — save one `ObservationRegistrar` (and its internal `Extent` heap object) per anchored hierarchy.

- **`_withBatchedUpdates` skips `drainIfOnMain` on non-Apple** — the post-batch `mainCallQueue.drainIfOnMain()` call is now gated on `canImport(Darwin)`. On Linux/Android/WASM no main-thread work is ever enqueued, so the drain was pure overhead (a `Thread.isMainThread` syscall on every batched write).

### Added

- **Swift 6.2 `defaultIsolation: MainActor` support** — `@Model`-annotated types now compile and behave correctly in modules that use Xcode 26's default project setting `defaultIsolation: MainActor`. All conformance extensions (`Model`, `Sendable`, `Identifiable`, `CustomReflectable`, `CustomStringConvertible`) and all framework-facing member declarations (`visit(with:)`, `_State`, `_makeState`, `_modelState`, `_modelStateKeyPath`, `_$modelContext`, `_context`, `_updateContext`) are now generated with explicit `nonisolated`. This is a no-op in modules without a default isolation; it is required so that SwiftModel's non-`@MainActor` internals can access model state without compile errors when the user module injects `@MainActor` as the default. See `Docs/Dependencies.md` for the companion patterns needed on dependency types and plain domain structs in such modules.

- **`SwiftModelMainActorTests` test target** — new conditional target (Swift 6.2+, `#if swift(>=6.2)`) that validates the full `@Model` feature set under `defaultIsolation: MainActor` module isolation: tracked properties, `@ModelDependency`, `node.task`, optional child models, and arrays of child models.

- **`withSetup`** — new modifier that runs a closure just before `onActivate()`. Use it to set `node.environment` or `node.local` keys that `onActivate()` reads (e.g. mode flags that guard which observers are registered). Unlike `withActivation`, which runs *after* `onActivate()`, `withSetup` closures run *before* it, so the model's own activation logic can see the configured values. The closure is called only when the model is anchored; if the model is never anchored, it is never called. Multiple `withSetup` calls are additive and run in declaration order.

- **`ModelOption.disableMainThreadObservation`** (internal) — opt-out for the dual-`ObservationRegistrar` main-thread bridge. On Apple platforms, mutations from background threads queue the main registrar's `willSet`/`didSet` via `mainCallQueue { @MainActor in … }` so SwiftUI/UIKit/AppKit consumers stay safely on main. Setting this option skips the main channel entirely — useful when no `Observable` consumer exists (server-side macOS, CLI tools, KVO-based AppKit apps). Non-Apple platforms (Linux, Android, WASM) behave as if this is always set; see the corresponding "Fixed" entry.

- **`$model.debug(_:)` on `@ObservedModel`** — view-side trigger logging. Call from inside `body` to log which key path on the wrapped model (or any descendant model the view reads) caused SwiftUI to invalidate that particular view. No initialiser changes required, no per-view `init` boilerplate even for models without default values — the body-side API attaches debug for the current render and removing the line auto-disables it on the next render. Mirrors the `debug:` field on `Observed`, `memoize`, `node.debug()`, and `observeModifications()`: takes a `DebugOptions` value honouring `triggers`, `name`, and `printer` (`changes` is ignored — covered by `node.debug(.changes)` on the model itself). The default label combines the wrapped model's type name with the call-site `#fileID:#line` (e.g. `"EditorModel at EditorMidBar.swift:42"`); pass `.init(name: "EditorMidBar")` for an explicit view-side label. All three trigger formats are supported: `.triggers(.name)` (default — minimal noise), `.triggers(.withValue)` (renders old → new via `customDump`), and `.triggers(.withDiff)` (structural −/+ diff, useful when the property is itself a model). The `printer` field accepts any `TextOutputStream & Sendable`, so a small `os_signpost(.event, …)` adapter routes view-invalidation events to Instruments without further wiring; see `Docs/Debugging.md` for the recipe. Works on **both** observation paths: the iOS 16 / macOS 13 `AccessCollector` path (where `ViewAccess` drives invalidation directly) and the iOS 17+ / macOS 14+ `ObservationRegistrar` path (where SwiftUI's `withObservationTracking` drives invalidation and `ViewAccess` is installed solely for debug emission with `suppressObjectWillChange` keeping it from firing a redundant invalidation signal). On the registrar path the install is **sticky-lazy**: until the first `$model.debug(…)` runs in a body, `@ObservedModel.update()` skips installing `ViewAccess` entirely (matching the release-build zero-cost path). The first `attachDebug` flips a sticky flag on the `@StateObject` access and schedules a priming `objectWillChange.send()` so the next render installs the access; from then on every render installs for the `@StateObject`'s lifetime (rebuilding the view with Cmd-R resets it). The body of `$model.debug(…)` is gated on `#if DEBUG` (the function signature is always present), so the call compiles to nothing in release — safe to leave in place when shipping, no `#if DEBUG` wrapping required at the call site. On release the registrar path preserves its zero-cost early-return regardless.

- **`ModelScope(debug:)` initialiser** — `ModelScope` now accepts a `DebugOptions` value at construction, mirroring `$model.debug(_:)` but configured at the scope's init rather than in `body`. Logs which property reads inside the scope's content closure invalidate the scope (rather than the parent view) — a natural way to split a large view's observation surface into smaller, individually-labelled regions for debugging. Default label is `"ModelScope at file:line"` (call-site `#fileID:#line`), overridable via `.init(name:)`. On the iOS 16 / macOS 13 `AccessCollector` path the scope's `ViewAccess` is installed as before; on iOS 17+ / macOS 14+ it's installed *only* when `debug` is non-nil, with `suppressObjectWillChange: true` so `withObservationTracking` continues to drive invalidation and the scope's access exists purely for debug emission. Wrap any sub-`View` in `ModelScope(debug: …) { … }` without restructuring the rest of the view tree.

- **`maxLines:` + `maxDepth:` on `.withValue` / `.value`** — `TriggerFormat.withValue` and `ChangeFormat.value` now take `(maxLines: Int = 20, maxDepth: Int = 4)`. `maxLines` post-truncates the rendered dump and appends `"… (N more line[s])"` when it overflows — protects production logs from huge value dumps (the case that triggered this work: a large `Timeline` value-struct rendered for hundreds of lines per trigger). `maxDepth` is passed through to `customDump` and short-circuits the Mirror walk at the given depth, which is the only knob that actually saves CPU on deeply-nested types. Defaults are symmetric bounded safety nets — pass `Int.max` on either field to opt out of that knob. Both shorthands `static var withValue: Self { .withValue() }` and `static var value: Self { .value() }` preserve backward compatibility at call sites that used the bare case spelling.

- **`captureAccessStack:` on `DebugOptions`** — the dedicated tool for "which read caused this trigger?". Set `captureAccessStack: 15` (or any frame count) and `willAccess` snapshots the body's raw return-address stack at access time, holds it alongside the access registration, and *only when that path actually fires a trigger* symbolicates it (via `backtrace_symbols(3)`) and appends a `\n  read from:\n    …` block to the trigger line. Trigger lines for properties that were read but never invalidated stay quiet — the signal-to-noise ratio for a complex view or expression goes from "one stack per read" to "one stack per actual re-render." Captures are cheap (raw return addresses stored as `[UInt]` bit patterns, no symbolication) and freed when access is unregistered. Free when the field is `nil`; no effect outside `DEBUG`. Honoured by every entry point that has a `willAccess` hook: `$model.debug(_:)` (`@ObservedModel`), `ModelScope(debug:)`, `Observed(debug:)`, `memoize(debug:)`, and `node.debug(_:_:)` (closure form). Ignored on `node.debug(_:)` (no-closure form) and `observeModifications(debug:)`, which observe mutations rather than reads. Composes with any `TriggerFormat` — the stack suffix appends to whatever the trigger line says (`.name` / `.withValue` / `.withDiff`). For memoize and Observed the stack identifies the body or helper that first registered the dependency inside the `produce` / observe closure, useful for nested-closure investigations. **The leading swift-model-internal frames** (`ViewAccess.willAccess`, `Context._modelSeed`, the `@dynamicMember` subscript, etc.) are automatically trimmed from each printed stack so the first visible frame is the user-code line that performed the read; deeper internal frames sandwiched between user frames (e.g. user → `memoize` → user `produce`) are preserved.

- **`AccessObserver` protocol + `FirstAccessObserver` + factories** — new read-side hook on `DebugOptions`. Where the existing `triggers` / `changes` format options report *mutations*, `accessObserver: (any AccessObserver)?` fires on every property *access* through the active debug observation — useful for custom telemetry on access patterns, or LLDB breakpoint trapping at the moment of read. Built-in `FirstAccessObserver` deduplicates by `(modelType, path)` and runs its action up to `limit` times per key. Factory helpers on `AccessObserver where Self == FirstAccessObserver`: `.firstAccess(limit:action:)` (custom action) and `.firstAccessBreakpoint(limit:)` (`raise(SIGTRAP)` so you can `bt` in LLDB and inspect the live reader frames; no-op in release). The hook fires *outside* swift-model's internal locks, so observers may freely perform expensive work (symbol resolution, breakpoint trap). Supported on `$model.debug(_:)`, `ModelScope(debug:)`, `Observed(debug:)`, `memoize(debug:)`, and `node.debug(_:_:)` (closure form). Silently ignored on `node.debug(_:)` (no-closure form) and `observeModifications(debug:)`, which observe mutations rather than reads. **For the most common "show me where this property was read from" investigation, prefer `captureAccessStack:` (above) — it gives you the same information stitched onto the trigger line instead of as a separate emit-on-every-access stream.**

### Fixed

- **`node.task(id:)` / `node.forEach(_, cancelPrevious: true)` — body interleaving across `id`-stream restarts** — when a new `id` value arrived while the previous body was mid-flight, the previous body's underlying `Task` was `.cancel()`-ed but `Task.cancel()` only flips a flag. A body that didn't hit another suspension point (or that had already passed its last one) would run to completion regardless — and could interleave its remaining writes with the new body's prefix through the model context lock. The classic shape is "two `task(id:) { value in … }` bodies both writing the same property with the post-suspension tail of the older one landing AFTER the newer one." Surfaced as `OnboardingTests.shortUsernameShowsInlineError` where the initial `""` body's `availabilityError = nil` write was clobbering the subsequent `"ab"` body's `availabilityError = "Username must be at least 3 characters"`. Fix: in `_forEachImpl`'s `cancelPrevious: true` branch the previous body's `TaskCancellable` is now retained, cancelled, and the outer for-await loop **awaits** `previousInner.underlyingTask?.value` before spawning the next body. The wrapped Task's outer `defer { onDone() }` (in `TaskCancellable`'s convenience initialiser) runs unconditionally — including when the inner `guard !Task.isCancelled` returns early without invoking the user closure — so the await resolves correctly even when cancellation arrives before the body is scheduled to run.

- **Writer-vs-reader lock-order race in `Context._modify` / `Context.stateTransaction` for `Model` / `ModelContainer` properties** — the previous writer sequence was `acquire context.lock → write reference.state → release context.lock → acquire TestAccess.lock → append valueUpdates → update lastState → fire _noteActivity`, with a gap between the two `release/acquire` steps. A reader (a predicate evaluator running on the test thread) holds `TestAccess.lock` from outside its evaluator and then takes `context.lock` to read `reference.state`. If the reader slipped into the writer's gap it could observe the new `reference.state` value while `valueUpdates` was still empty for that path, run its assertion-clearing pass against an empty entry list, and return `.passed` — leaving the entry to survive to the trait's end-of-test exhaustion check. The race was only observable for `@ModelContainer` / `@Model`-typed properties (`isContainerTypeValue` / `isModelTypeValue` short-circuits `isEqualIncludingIds`'s in-flight detection); the closure-typed associated values in `RecordMeeting.Destination.speechRecognizerFailed(discard:)` made the leaf-access backstop missing too. Fix: a new `ModelAccess.acquireWriteLock()` / `releaseWriteLock()` pair (no-op default; `TestAccess` overrides to grab its `NSRecursiveLock`) is called by `Context._modify` and `Context.stateTransaction` **before** acquiring `context.lock`, matching the reader's `access.lock → context.lock` order. The writer now holds `TestAccess.lock` across the entire write + `valueUpdates` append + `_noteActivity` sequence; readers cannot observe an inconsistent intermediate state. `Tests/SwiftModelTests/WriteLockOrderingTests.swift` covers both the lock-ordering contract directly and the end-to-end behaviour.

- **`ContainerCursor.get` force-unwrap when an element is removed concurrently with a child write** — `AnchorVisitor.visitCollection`'s lazy element-path maker (consulted by `rootPathTree()` when `TestAccess` / undo observation queries `rootPaths`) used `coll.first(where: { $0.id == typedID })!` to read the element through the cursor. Under x100 stress in `SearchTests`, the parent's `\.results` could be updated (element dropped from `lastState`) **before** the child's pending `detailLine` write reached `TestAccess.didModify`'s rootPaths walk — the force-unwrap then crashed the test. Fix: the maker signature now also takes a fallback element value (the child context's current live model captured at maker-invocation time). The cursor's `get` returns the fallback when the element has been concurrently removed, so the resulting "from" description is the last live model value — acceptable for a write that semantically targets a freshly-removed element. The change is API-internal (no public surface).

- **Pre-anchor crash on first-property assignment with no default value** — extends the fix from the previous release (which covered child `@Model` properties) to non-Model property types. A `@Model` whose first-declared property had no default value and a non-Model type (plain struct, `Equatable` struct, tuple, etc.) could trap with `Fatal error: UnsafeRawBufferPointer with negative count` in `_pop<RawKeyPathComponent.Header>` when a user-written initialiser assigned the property before the model was anchored — typically surfacing through `swift-dependencies`'s static-`liveValue` initialisation. The pre-anchor `_modify` path in `_ModelSourceBox`'s three non-`Model` write subscripts (disfavoured generic, `T: Equatable`, and the parameter-pack overload) now yields directly into the backing key path instead of taking a local copy first, mirroring the `T: Model` overload. The local-copy pattern is still used when the model is `_isLive` (storage is fully initialised in that mode).

- **`node.memoize { … }` observation isolation across both paths and both branches** — outer observers of a memoized property (a SwiftUI body's `withObservationTracking`, a `ViewAccess` from `$model.debug` / `ModelScope`, a debug collector, a `TestAccess`) now only ever depend on the memoize *sentinel* key path, never on the underlying properties read inside `produce`. Two fixes that together close the leak: (1) `update()`'s `withObservationTracking` branch wraps `access()` in `usingActiveAccess(nil)` so swift-model's outer `ModelAccess` is shielded during the cache-miss / first-access branch; (2) the dirty-recompute branch (which calls `produce()` directly, outside `update()`, to return a fresh value synchronously) now wraps that call in a new `isInsideMemoizeProduce` thread-local that our `Context.willAccessDirect` and `Context.willAccessSyntheticPath` dispatchers read at the very top — when set, they skip both the swift-model `ModelAccess.willAccess` dispatch *and* Apple's `registrar.access(...)`. Because we own those call sites we can suppress the Apple-side `_AccessList` registration entirely (rather than just wrapping in a discarded inner `withObservationTracking`), so the fix also closes the registrar-level leak that previously made a SwiftUI body observing a memoized property re-render whenever any underlying dependency changed, even when the memoized value was `isSame` after recompute. Memoize's own dependency tracking is unaffected: the cache-miss branch uses `update()`'s `observe()` (not flagged); the dirty-recompute branch doesn't re-track because the async `performUpdate` does that later via the same `observe()` (also not flagged).

- **Dep context instance mismatch** — when a `@Model` dependency (dep context) resolves another dependency via `node[Dep.self]`, `nearestDependencyContext` now starts its search from the parent rather than the dep context itself. This ensures the root's explicit `withAnchor { $0[Dep.self] = … }` override wins over the dep model's own `testValue` dep defaults, regardless of dep-loop ordering. Previously, non-deterministic dictionary iteration could cause the dep context to find its own dep instance (D1) while root writes went to a different instance (D2), resulting in `Observed { … }` streams that never fired.

- **Stored-child read-modify-write dep pollution** — when a stored child's `withDependencies` closure performed a read-modify-write on an inherited dep model (e.g. `$0.envProp.state = "childDefault"`), the mutation bypassed `ModelDependencies.subscript` and mutated the shared `Reference` in place, contaminating the parent's `dependencyModels` entry. The parent's dep loop then hit the `_PendingDepKey` cache (same `modelID`) and reused the child's dep context, causing the parent to see the child's overridden value instead of the anchor's explicit two-step override. Fix: dep model entries are snapshotted via `initialDependencyCopy` before `withContextAdded` runs. If the snapshot's `_stateVersion` differs after `withContextAdded`, the clone (correct pre-RMW state, independent `modelID`) is used for the parent's dep context instead.

- **Swift exclusivity violation when replaced property deinits read sibling properties** — in three call paths (`Context._modify`, `_threadLocalStoreOrLatest`, `Reference.clear`), the old property value could be destroyed while `Reference.state` was still exclusively held. If the value's `deinit` (e.g. a stored closure) read any model property on the same model, it triggered a fatal "Simultaneous accesses" exclusivity violation. Fixed by pinning the old value alive until after exclusive access ends (`defer { _fixLifetime(oldValue) }` / `withExtendedLifetime`).

- **Crash at construction and teardown for models with class-reference-containing properties** — `Reference._genesisState` was previously initialised via `_zeroInit()` (all-zero bytes). For property types whose value representation uses a class reference (e.g. `SwiftUI.ScrollPosition`, any struct with a `class` field), all-zero memory is not a valid Swift value; accessing or retaining it crashes. Fixed by initialising `_genesisState` to `state` (the model's actual initial value) in `Reference.init`. `Reference.clear()` now stores genesis into `state` instead of calling `_zeroInit()`, ensuring all reads on a cleared reference return valid values.

- **`@Model` macro: duplicate conformance extensions** — when a user declared `CustomStringConvertible` on their `@Model` type (in the inheritance clause or a separate extension), the macro would still emit an `extension MyType: CustomStringConvertible, CustomDebugStringConvertible { … }` block. The compiler rejected duplicate conformances. Fixed by checking the real compiler's `protocols` parameter (which only lists unsatisfied conformances) instead of inspecting the inheritance clause; `CustomStringConvertible` and `CustomDebugStringConvertible` are now synthesised independently so a user-provided `description` suppresses only the description extension, not `debugDescription`.

- **Observation silently dropped on non-Apple platforms** — `Observed { … }` and similar consumers stopped firing on Linux, Android, and WASM whenever the read happened on the platform's main thread (e.g. inside `onActivate()` called from `withAnchor()` on Android's JNI-invoked main thread). SwiftModel was registering main-thread accesses against a separate `mainObservationRegistrar` whose `willSet`/`didSet` notifications are bridged through `mainCallQueue { @MainActor in … }` — and on Android the `@MainActor` task never executes because Android's UI thread runs Android's `Looper`, not libdispatch's main queue. Non-Apple platforms now route every access through `backgroundObservationRegistrar`, whose notifications fire synchronously on the mutating thread.

- **`willSet`-before-mutation ordering preserved when already on the main thread** — when the dual-registrar split runs synchronously on the main thread, both registrars now fire `willSet` *before* the caller mutates and `didSet` *after*, matching `ObservationRegistrar`'s documented semantics and the pre-dual-registrar behaviour. When the mutation happens off the main thread, the main registrar's `willSet`/`didSet` continue to fire as a post-mutation bundle on `@MainActor` (the strict pre-mutation ordering isn't reachable without blocking the mutating thread). The background registrar always uses strict ordering on the mutating thread.

- **Simultaneous-access trap when a write expression reads any other model property on the RHS** — `Context.subscript[statePath:isSame:accessBox:]._modify` and the three non-`Model` write overloads of `_ModelSourceBox.subscript[write:access:]` previously `yield`ed `&reference.state[keyPath: …]` directly, holding an exclusive dynamic borrow on `Reference.state` (the class-backed `_State` struct) for the entire duration of the user's mutation expression. Any access on the same `Reference.state` during the yield — read or write, regardless of key path — would trip Swift's law of exclusivity with a fatal `"Simultaneous accesses to 0x…, but modification requires exclusive access"` trap. The patterns that hit this in practice include `model.x = model.y + 1`, `model.x = model.x + 1`, `model.x += model.x`, `model.items.append(model.intValue)`, and the optional-chained `model.x?.field = model.x.map { … } ?? .default` shape (which is what surfaced this in a downstream app's editor). Fixed by adopting the same local-copy + write-back pattern that `stateTransaction` already uses: the user's mutation expression runs against a local `var`, the borrow on `reference.state` ends before the yield, and a single write-back store re-acquires it briefly after the yield returns. The companion `_read` fix (commit 776f453) covered the read-then-modify direction; this completes the pair. The fully-anchored `<T: Model>` write subscript already used the safe pattern and is unchanged. A known limitation remains for the pre-anchor / live yield in the `<T: Model>` overload, which cannot pre-read because zero-initialised `@Model` fields trap on key-path read — compound writes through a child `@Model` property during a user-written `init()` whose RHS reads `self` can still trip the check; documented inline.

### Removed

All APIs that were deprecated in prior releases have been removed:

- **`node.uniquelyReferenced() -> AsyncStream<Bool>`** — use `node.isUniquelyReferenced` instead. The property participates in the full observation system (`Observed { node.isUniquelyReferenced }`, `node.onChange(of: node.isUniquelyReferenced)`, `node.memoize`, SwiftUI views) and fires only on parent-relationship changes rather than on every modification in the hierarchy.

- **`UsingModel`** — use `ModelScope { … }` instead, capturing models from the enclosing scope.
- **`observeAnyModification()`** — use `observeModifications()` for identical behaviour; the new API adds scope, kind, and predicate filtering.
- **`model.andTester(exhaustivity:withDependencies:)`** — use `model.withAnchor()` inside `@Test(.modelTesting)` instead.
- **`tester.assert { }` / `tester.assert(_:)` / `tester.unwrap(_:)`** — use the global `expect { }` and `require(_:)` functions instead.
- **`TestProbe.install()`** — probes auto-register on creation and on every call.
- **`expect(timeoutNanoseconds:)` / `require(_:timeoutNanoseconds:)`** — timeout is no longer configurable; remove the `timeoutNanoseconds` parameter.
- **`ExpectMode` / `expect(.settling) { }`** — use `settle { }` instead.
- **`_ModelTestingTrait`** typealias — use `ModelTestingTrait` directly.
- **`node.context`** — use `node.local` or `node.environment` depending on the desired propagation.
- **`node.removeContext(_:)`** — use `node.removeLocal(_:)` or `node.removeEnvironment(_:)`.
- **`ContextKeys` / `ContextValues`** — use `LocalKeys` / `LocalStorage` or `EnvironmentKeys` / `EnvironmentStorage`.
- **`node.transaction(_:) rethrows`** — transactions do not roll back on error; compute values outside the transaction, then apply them in a non-throwing `transaction { }` closure.
- **`model.andAnchor(function:andDependencies:)`** — use `model.returningAnchor(withDependencies:)` instead.
- **`model._printChanges(name:to:)`** — use `model.debug()` instead.
- **`model._withPrintChanges(name:to:)`** — use `model.withDebug()` instead.

### Tests

- **Memory layout regression tests** — `MemoryTests` verifies that `_ModelSourceBox` is 8 bytes, `_ModelAccessBox` is 8 bytes, and a zero-field `@Model` struct is 16 bytes total.
- **Init accessor sequencing tests** — `ModelInitAccessorTests` covers init-accessor ordering, zero-init fallbacks, nested models, property-default capture sequencing, and custom inits with child-model collections (regression guard for the `self.property` requirement).
- **Lazy context field tests** — `LazyContextFieldTests` verifies that lazy backing stores (`cancellations`, `memoizeCache`, `contextStorage`, `preferenceStorage`, `observationRegistrar`) remain `nil` until first use.
- **Benchmark harness** — `LazyContextBenchmarks` provides a repeatable in-process benchmark for CI performance regression detection.
- **`WriteLockOrderingTests`** — regression guard for the writer-vs-reader lock-order race. `writerAcquiresAccessWriteLockAroundEachContextWrite()` installs a `RecordingAccess` (a `ModelAccess` subclass that logs each `acquireWriteLock` / `releaseWriteLock` call) and asserts that `Context._modify` calls them in strict pairs around every property write — catches accidental removal of the calls without depending on timing-sensitive race reproduction. `taskWriteOfContainerPropertyIsAssertedByRequire()` is an end-to-end smoke test using a `ModelContainer`-typed property written from an activation task.
- **`TaskIdSerializationTests`** — regression guard for the `task(id:)` body-interleaving race. Spawns rapid `id` changes against a body that performs a long synchronous tail after a suspension point (mimicking the `OnboardingTests.shortUsernameShowsInlineError` failure pattern); fails with `maxConcurrentBodies > 1` if `_forEachImpl` lets the previous body's tail race the next body's prefix.
- **`ReactiveWaitInfrastructureTests`** — covers the `_pendingExpects` state machine: predicate registration, deadline cancellation via `GlobalTickScheduler`, debounce / quiet-window settle, `bg.onIdle` integration, cancellation propagation, and the all-pass / first-failure semantics that `expect { … }` exposes to user code.
- **`CrossModelObservationTests`** — covers observation paths that span model boundaries (parent reading from child, sibling reading via dependency context, environment-storage propagation visibility).
- **Test target split** — the monolithic `SwiftModelTests` is split into three:
  - `SwiftModelTests` (default) — the bulk of behaviour and regression tests; no `InlineSnapshotTesting` dependency.
  - `SwiftModelSnapshotTests` — `OutputSnapshotTests`, `DebugTests`, `PrivatePropertyTests`, `TransitionsTests`, `AssertIssueSnapshot` helpers. All `InlineSnapshotTesting` usage is contained here; lets us scope `swift-snapshot-testing`'s Apple-only types to a single target.
  - `SwiftModelBenchmarkTests` — `CoalescingBenchmarks`, `LazyContextBenchmarks`, `MemoizePerformanceTests`, `TestTags`. Skipped from the default test plan and from `swift test` invocations on CI (`--skip SwiftModelBenchmarkTests`); run on-demand via the existing `swift-model-benchmarks` Xcode test plan or `swift test --filter SwiftModelBenchmarkTests`.

  Effect on `swift test --skip Foo --skip Bar` CI invocations: the three per-file `--skip` flags collapse into a single `--skip SwiftModelBenchmarkTests`. Effect on local test plans: the default `swift-model` Xcode test plan now runs `SwiftModelTests` + `SwiftModelSnapshotTests` (and the example/macro/main-actor targets as before); `SwiftModelBenchmarkTests` is intentionally omitted. The `swift-model-benchmarks` plan now targets `SwiftModelBenchmarkTests` directly (no `selectedTags: [.benchmark]` filter needed).

---

## [0.15.0] — observeModifications() with Scope, Kind, and Predicate Filtering

### Added
- **`observeModifications(scope:kinds:where:debug:)`** — replaces `observeAnyModification()` with rich filtering options:
  - `scope: ModificationScope` — narrow or widen which hierarchy levels trigger: `.self`, `.children`, `.descendants`, or combinations (default: `[.self, .descendants]`)
  - `kinds: ModificationKind` — filter by change category: `.properties`, `.environment`, `.preferences`, `.parentRelationship`, or `.all` (default). Use `kinds: .properties` to skip environment/preference noise in autosave scenarios
  - `where: (@Sendable (Any) -> Bool)?` — model-type predicate; return `true` to include the emission. Useful for filtering to a specific protocol or type in large hierarchies
  - `debug: DebugOptions?` — pass `.triggers()` to print a line for each emission with model name, kind, and depth. Only active in DEBUG builds
- **`node.excludeFromModifications(_ paths:)`** — declares specific properties of a model as "transient": their changes will not trigger any `observeModifications()` registered on this model or its ancestors. Useful for caches, scroll positions, and other volatile state. Declared in `onActivate()`, mirrors the `trackUndo(_ paths:)` API. Only affects `observeModifications()` — other observation mechanisms are unaffected
- **`ModificationKind`** — new `OptionSet` type categorising modification kinds (`.properties`, `.environment`, `.preferences`, `.parentRelationship`, `.all`)
- **`ModificationScope`** — new `OptionSet` type describing hierarchy depth (`.self`, `.children`, `.descendants`)

### Deprecated
- **`observeAnyModification()`** — superseded by `observeModifications()`. Replace `observeAnyModification()` with `observeModifications()` for identical behaviour; use the new parameters to filter as needed

---

## [0.14.1] — ModelScope + iOS 16 Bug Fixes

### Added
- **`ModelScope`** — new SwiftUI view that scopes observation to its content, preventing unnecessary parent re-renders. Wrapping reactive content in `ModelScope` confines observation to that sub-tree: only `ModelScope` re-renders when its accessed properties change, leaving the parent unaffected. Also fixes an iOS 16 issue where model properties accessed inside lazy `@ViewBuilder` closures (`.sheet`, `.popover`, `GeometryReader`, `NavigationStack` destinations) were not observed. On iOS 17 and later, `ModelScope` is a transparent pass-through — the platform already scopes observation per view boundary.

### Deprecated
- **`UsingModel`** — superseded by `ModelScope`. Replace `UsingModel(model) { model in … }` with `ModelScope { … }`, capturing the model from the enclosing scope. `ModelScope` naturally handles multiple models accessed in the same closure.

### Fixed
- **`@MainActor` missing from `mainCallQueueDrainLoop`** — on iOS 16, `objectWillChange.send()` could fire off the main thread after the drain loop's first `Task.yield()` suspension, breaking the `AccessCollector` observation path. Adding `@MainActor` ensures every batch — including post-yield batches — runs on the main thread.
- **`containerIsSame` for `@ModelContainer` enums** — when an enum conforming to `Equatable` (via `@ModelContainer` synthesis or explicitly) was written with the same value, the write was incorrectly treated as a mutation, triggering spurious view re-renders and `onChange` callbacks. The equality check is now performed before recording a modification.

---

## [0.14.0] — Exhaustivity Improvements + Convenience Helpers

### Added
- **`node.task(id:)`** — cancel-in-flight convenience. `node.task(id: query) { q in … }` restarts the async task whenever the expression changes and cancels the in-flight task first. Equivalent to `node.task { node.forEach(Observed { query }) { q in … } }` but more concise.
- **`node.onChange(of:)`** — lightweight helper to react to a value change without a full `forEach` loop.
- **Transitions exhaustivity** — new `Exhaustivity.transitions` category. When a `@Model` enum switches cases, the test framework tracks the transition and fails if it goes unasserted, just like state and event exhaustivity. Transitions within a transaction are grouped as a single update.
- **Private property exclusion from exhaustivity** — `private var` and `fileprivate var` properties are automatically excluded from exhaustivity tracking. Tests no longer fail for internal state that the test cannot observe. `private(set) var` (public getter) is still tracked normally.
- **`@ModelDependency(\.continuousClock) var clock: any Clock<Duration>`** — alternative property-wrapper form to `node.clock` for consistency with the general `@ModelDependency` pattern.
- Additional compile-time diagnostics in the `@Model` macro for common misuse patterns.

### Changed
- **`DebugOptions` API** — improved syntax for `model.withDebug(…)` / `model.debug(…)` options. Options are now more composable and self-documenting.
- **State not exhausted error messages** — failure messages now show a structured diff of the unexpected state changes instead of a raw description.
- **Exhaustivity type** — simplified option-set API; redundant overloads removed.
- **`swift-async-algorithms` removed from library target** — internal `eraseToStream()` and `removeDuplicates()` helpers replace the package dependency. `swift-async-algorithms` is kept as a test-only dependency (`AsyncChannel` is used in a small number of test files).
- **Pre-Swift 6.1 guard on `@Test(.modelTesting)`** — using `.modelTesting` on Swift 6.0 now calls `reportIssue` with a clear migration hint to `withModelTesting { }` instead of failing silently.

### Fixed
- **Deadlock in test infrastructure** — `invokeDidModify` now returns a `(() -> Void)?` callback that callers invoke *after* releasing the lock. Combined with per-test `BackgroundCallQueue` isolation (via `_BackgroundCallLocals` task-local), this eliminates a class of deadlock that could occur when multiple tests ran concurrently.
- **Lock-ordering inversion in `Context.rootPaths`** — fixed a lock-ordering inversion that could deadlock when accessing root paths concurrently with context teardown.
- **Exhaustivity tracking races** — each `@Test(.modelTesting)` test now receives an isolated `BackgroundCallQueue`, preventing exhaustivity assertions from leaking between concurrent tests.

### Performance
- `@inlinable` annotations added to hot paths in the observation and context subsystems.
- Lazy allocation of cancellations, observation registrars, and context dictionaries — reduces memory footprint for models that don't use every feature.

### Documentation
- README restructured into a ~200-line landing page. Full reference content lives in `Docs/` subdocuments: `Models.md`, `Lifecycle.md`, `Events.md`, `Dependencies.md`, `Navigation.md`, `HierarchyAndPreferences.md`, `Testing.md`, `Undo.md`, `Debugging.md`, `TransitionsDesign.md`.

---

## [0.13.1] — Concurrency Fixes, Cross-Platform CI & README Badges

### Fixed
- **Memoize stale cache after concurrent reset** — fixed a race in the `withObservationTracking` (async) path where `performUpdate`'s `onUpdate` could recreate a cache entry removed by `resetMemoization`, leaving a stale value with no active subscription. Also preserved the `isDirty` flag when a concurrent mutation occurs between `observe()` and `onUpdate()`.
- **Memoize dirty flag lost in sync path** — fixed `wrappedOnUpdate` unconditionally clearing `isDirty` to `false`, losing dirty flags set by concurrent mutations between `produce()` and the cache write. Also added a guard against re-creating entries removed by `resetMemoization`.
- **ARC race in `onRemoval`** — deferred release of memoize cache entries to outside the context lock, preventing a crash when GCD-dispatched `performUpdate` closures raced with `_memoizeCache.removeAll()` during teardown.
- **TestAccess race** — fixed a race condition in `TestAccess`.

### Changed
- **CI Linux tests run serially** (`--no-parallel`) to avoid cooperative thread pool saturation on 2-vCPU runners.
- **BackgroundCallQueue** reverted to GCD-based drain on Apple/Linux for more predictable scheduling.
- Several flaky tests restricted to `AccessCollector`-only path where `withObservationTracking` async timing caused spurious failures.

### Added
- **WASM support** — library compiles for `wasm32-unknown-wasip1` (compile-check in CI).
- **Android support** — test target compiles for `aarch64-unknown-linux-android28` (build-check in CI).
- **CI badges** — per-platform badges in README: macOS and Linux (tests), Android and WASM (build).

---

## [0.13.0] — Context Storage API Split + Named Tasks + Settle API

### Added
- **Named tasks** — `node.task` and `node.forEach` now accept an optional `_ name: String? = nil` parameter. When provided, the name is passed to Swift's `Task(name:)` and surfaced in test exhaustion failure messages so it's immediately clear which task was still running. When omitted, a name is synthesised automatically from the call site: `"onActivate() @ Counter.swift:42"`.
- **`forEach` unhandled error reporting** — when `catch:` is omitted from `node.forEach` and the upstream sequence throws (or the operation throws with `abortIfOperationThrows: true`), `reportIssue` is called at the call site. In test mode this fails the test; in debug production builds it triggers an `assertionFailure`. Per-element errors with `abortIfOperationThrows: false` (the default) remain intentionally swallowed as before.
- **`node.local`** — new accessor for node-private storage. Reads and writes are isolated to the node; descendants do not inherit the value.
- **`node.environment`** — new accessor for top-down propagating storage. Writes are visible to all descendants (equivalent to the old `.environment` propagation).
- **`LocalKeys` / `LocalStorage`** — namespace and descriptor type for declaring node-private storage keys.
- **`EnvironmentKeys` / `EnvironmentStorage`** — namespace and descriptor type for declaring top-down propagating storage keys.
- **`node.removeLocal(_:)`** — removes a local storage value back to default.
- **`node.removeEnvironment(_:)`** — removes a local override, causing the node to inherit from its nearest ancestor again.
- **`Exhaustivity.environment`** — new exhaustivity category for `node.environment` writes (separate from `.local`).
- **`settle()` function** — standalone function that waits for activation tasks to enter their body, runs an idle cycle until no state changes occur, then resets the exhaustivity baseline. Four overloads: builder, no-predicate, `Bool` autoclosure, and `TestPredicate`.
- **`settle(resetting:)` parameter** — controls which exhaustivity categories are reset after settling. Accepts an `Exhaustivity` value (default `.full`). Use `resetting: .full.removing(.events)` to keep tracking events across the settle boundary. Categories: `.state`, `.events`, `.tasks`, `.probes`, `.local`, `.environment`, `.preference`.
- **Rich settle timeout diagnostics** — when settle times out, the failure message now includes details about which activation tasks are still running, pending state changes, and the current model state.

### Deprecated
- **`node.context`** — use `node.local` or `node.environment` depending on the desired propagation.
- **`node.removeContext(_:)`** — use `node.removeLocal(_:)` or `node.removeEnvironment(_:)`.
- **`ContextKeys` / `ContextValues`** — use `LocalKeys` / `LocalStorage` or `EnvironmentKeys` / `EnvironmentStorage`.
- **`Exhaustivity.context`** — use `[.local, .environment]` to cover both, or target one specifically.
- **`timeoutNanoseconds` on `expect`/`require`/`tester.assert`** — timeout is no longer needed. The framework uses activity-relative idle detection with a fixed 5-second hard cap instead of user-configurable timeouts.

### Changed
- Debug trigger output now shows `ModelType.local.keyName` / `ModelType.environment.keyName` instead of the generic `ModelType.context.keyName`.
- Exhaustion failure messages now say "Local not exhausted" / "Environment not exhausted" instead of "Context not exhausted".
- Settling now uses `modificationCount`-based idle detection instead of configurable timeouts. A fixed 5-second hard cap replaces the previous 30-second cap.

---

## [0.12.0] — Testing Overhaul & Swift 6.1+

### Added
- **`@Test(.modelTesting)` trait** — new primary testing API. Annotate a `@Test` or `@Suite` with `.modelTesting`; call `model.withAnchor()` inside the body and the model automatically connects to the test scope. Use the global `expect { }` and `require(_:)` functions for assertions. Requires Swift 6.1+ (`TestScoping`).
- **`withModelTesting { }` scope function** — inline testing scope for tests that must observe post-deallocation side-effects (teardown logs, `onCancel` callbacks). Models anchored inside the closure are torn down when the closure returns, before the test function exits.
- **`withExhaustivity(_:)` / `withExhaustivity(_:_:)` functions** — temporarily adjust exhaustivity for a portion of a test body without affecting the enclosing scope.
- **`TestProbe` auto-registration** — probes now auto-register with the active `.modelTesting` scope at creation time and on every call; no explicit setup required.
- **`@ModelContainer` Hashable and Identifiable synthesis** — declare `Hashable` on a `@ModelContainer` enum and the macro synthesises `==` and `hash(into:)`; `Identifiable` is also synthesised with a stable `id`. `@Model` associated values compare and hash by identity; `Equatable`/`Hashable` value types use their natural equality. Manual implementations suppress synthesis.
- **GitHub Actions CI** — macOS (`macos-15`, latest Xcode) and Linux (Swift 6.1, 6.2, 6.3).
- `Documentation.docc` landing page and `.spi.yml` for Swift Package Index hosted docs.

### Changed
- **Minimum Swift version is now 6.1** — required for `TestScoping`, which makes the `.modelTesting` trait fully functional.
- **Linux is now a supported platform** — removed Apple-only `platforms:` restriction from `Package.swift`.
- `ModelID.description` now includes the raw integer value for easier debugging.
- `Model` is now `@unchecked Sendable` — the locking discipline is internally maintained.
- `node.transaction { }` no longer `rethrows` — transactions have no rollback; compute new values first, then apply them inside the transaction.
- Comprehensive `///` doc comments across all public API.

### Deprecated
- `model.andTester(options:withDependencies:)` — use `model.withAnchor()` inside `@Test(.modelTesting)` instead.
- `tester.assert { }` / `tester.unwrap { }` — use the global `expect { }` / `require(_:)` functions instead.
- `TestProbe.install()` — probes auto-register on creation and on every call; explicit `install()` is no longer needed.

---

## [0.11.0] — Debug API Overhaul

### Added
- **New debug API** — `model.withDebug([DebugOptions])` and `model.debug([DebugOptions])` replace `_printChanges` / `_withPrintChanges` with a composable, configurable system:
  - `.triggers()` — print which property triggered each update. Formats: `.name` (default), `.withValue` (old → new), `.withDiff` (structured diff of the triggering property).
  - `.changes()` — print the state diff after each update. Styles: `.compact` (default, only changed lines and structural ancestors), `.collapsed` (unchanged siblings shown as `… (N unchanged)`), `.full` (complete before/after context).
  - `.name("label")` — prefix all output with a custom label.
  - `.printer(stream)` — redirect output to a custom `TextOutputStream`.
  - `.shallow` — observe only the root model's own properties, not descendants.
  - Debug options accepted by `node.memoize(for:debug:)` and `Observed(debug:)` to trace individual computed values and observation-driven side effects.
  - Context and preference write triggers are now shown in debug output.

### Fixed
- Fixed races in `memoize` that caused it to stop observing updates after the first invalidation.
- Fixed two data races in context storage access.
- Fixed a regression in dependency forwarding inside `node.task` closures.
- Fixed an infinite loop in `TestAccess`.
- Fixed a deadlock in debug print diff.
- Improved observation and `memoize` to use model identity comparison, avoiding spurious re-evaluations.

---

## [0.10.1] — Bug Fix

### Fixed
- Fixed a deadlock in `TestAccess` when accessing property names concurrently.

## [0.10.0] — Context and Preferences

### Added
- **`node.context`** — top-down context propagation across the model hierarchy. Declare keys by extending `ContextKeys` with `ContextStorage` descriptors. Supports `.environment` propagation for values that automatically flow to all descendants.
- **`node.preference`** — bottom-up preference aggregation. Declare keys by extending `PreferenceKeys` with `PreferenceStorage` descriptors and a `reduce` closure.
- **`node.touch(\.property)`** — force observation notifications for a property, bypassing the `Equatable` deduplication check. Useful when external backing state mutates in-place.
- `Exhaustivity` now tracks `.context` and `.preference` writes in addition to state, events, tasks, and probes.

### Fixed
- Fixed recursive and deadlock bugs in preference storage.
- Fixed deadlock in `TestAccess` property name helper.

---

## [0.9.0] — Undo/Redo and `node` Visibility

### Added
- **Built-in undo/redo** via `node.trackUndo()`. Call from `onActivate()` to register which properties participate. Supports `ModelUndoStack` (programmatic), `UndoManagerBackend` (system Cmd+Z), selective tracking by key path, and exclusion.
- `Duration`-based timeout overloads for `tester.assert()` and `tester.unwrap()`.
- `showSkippedAssertions` on `ModelTester` — print unasserted effects without failing, for debugging.

### Changed
- `node` is now the primary way to access the model runtime; the underlying `_$modelContext` property is hidden.
- `@ModelIgnored` and `@ModelTracked` renamed to `@_ModelIgnored` and `@_ModelTracked` to make their internal nature explicit.

### Fixed
- Fixed a data race in the undo system.
- Improved `TestAccess` assertion wait behaviour for stressed test environments.
- Fixed forwarding of model dependencies inside `node.task` closures.

---

## [0.8.0] — Swift Testing, Samples, and Observation Polish

### Added
- All tests migrated from XCTest to Swift Testing (`import Testing`).
- `node` property made `public` with full doc comments.
- All example apps updated to compile on macOS and bundled in a workspace with a test plan.
- `node.transaction { }` — atomic multi-property mutations; observation callbacks deferred until completion.
- Extensive `memoize` documentation and test coverage.

### Changed
- `ObservedModel` now uses `withObservationTracking` on iOS 17+ / macOS 14+ when available.
- `Observed` coalesces updates by default.
- Removed deprecated `DebugHook.record` hooks.

### Fixed
- Fixed nested `memoize` crash.
- Fixed dirty-tracking race in memoized computed properties.
- Numerous flaky test fixes.

---

## [0.7.0] — Dictionary Support and Cleanup

### Added
- `Dictionary` conforms to `ModelContainer` when its values conform to `ModelContainer`.

### Removed
- Removed deprecated `change` and `update` key-path-based stream APIs (superseded by `Observed`).

### Changed
- `memoize` extended to accept any user-provided key string; `resetMemoization` added.

---

## [0.6.0] — `Observed` Stream

### Added
- **`Observed { ... }` stream** — observe any model properties accessed in a closure. Emits when any accessed property changes. Replaces the old `change`/`update` key-path APIs. Use with `node.forEach(Observed { count }) { ... }` or directly as an `AsyncSequence`.
- `Observed` deduplicates consecutive equal values for `Equatable` types.

### Deprecated
- Key-path-based `change` and `update` stream methods (removed in 0.7.0).

---

## [0.5.0] — Hierarchy Traversal and Memoization

### Added
- **`node.reduceHierarchy` / `node.mapHierarchy`** — traverse and query any portion of the model hierarchy by `ModelRelation` (`.self`, `.parent`, `.ancestors`, `.children`, `.descendants`, `.dependencies`).
- **`node.memoize(for:) { }` — cached computed properties that auto-invalidate when observed dependencies change.
- `node.forEach` with `cancelPrevious: true` — cancel the previous element's async work when a new value arrives.
- Equatable deduplication for model property writes — writing the same value is a no-op; no observers are notified.

---

## [0.4.0] — Swift 6 Strict Concurrency

### Changed
- **Swift 6 language mode** (`swiftLanguageModes: [.v6]`) — all code is strict-concurrency-safe.
- Replaced `XCTFail` with `reportIssue` from `IssueReporting` for runtime diagnostics in tests.
- `Cancellable` protocol now conforms to `Sendable`.

### Added
- `node` accessible from model extensions in separate files (changed to `internal`).
- `node.mapHierarchy` / `node.reduceHierarchy` — parent/ancestor access helpers.
- Events from types conforming to a protocol (not just concrete `Model` types) via `node.event(fromType:)`.

---

## [0.3.0] — Model Sharing and `@ModelDependency`

### Added
- **Model sharing** — the same model instance can live at multiple points in the hierarchy simultaneously. Events from shared models are coalesced; `onActivate` runs once; the model is deactivated when the last reference is removed.
- **`@Model` types as dependencies** — conform a model to `DependencyKey` to make it a shared dependency, automatically inserted into the hierarchy on first access.
- **`@ModelDependency` macro** — convenient shorthand for accessing model dependencies as computed properties.
- `ModelDependencies` wrapper — `@dynamicMemberLookup` over `DependencyValues`, used in `andTester { }` and `withAnchor { }` dependency override closures.
- Example apps: `SharedState`, `SignUpFlow`, `SignUpFlowUsingDependency`.

---

## [0.2.0] — Data Race Fixes

### Fixed
- Fixed data races in `Context`.
- Fixed `InternalCancellables` to hold weak reference to `Cancellations` (prevents retain cycles).
- Fixed regression with nested transactions.

---

## [0.1.0] — Initial Release

- `@Model` macro — synthesizes observable storage, `Model`/`Identifiable`/`Sendable`/`CustomStringConvertible` conformances, and the `node` property.
- `@ModelContainer` macro — synthesizes `visit(_:)` for hierarchy traversal.
- `ModelAnchor` / `withAnchor()` / `andAnchor()` — root lifetime management.
- `ModelNode` — access to `task`, `forEach`, `send`, `event`, `onActivate`, `cancelAll`, `cancellationContext`, `onCancel`, dependency access, and more.
- `ModelTester` / `TestProbe` / `Exhaustivity` — exhaustive testing of state, events, tasks, and callbacks.
- `@ObservedModel` — SwiftUI property wrapper providing bindings and fine-grained observation.
- `swift-dependencies` integration for dependency injection and overrides.
- `_printChanges()` / `_withPrintChanges()` — debug-build state change printing.
- Example apps: `CounterFact`, `Standups`, `TodoList`.

[Unreleased]: https://github.com/bitofmind/swift-model/compare/1.0.1...HEAD
[1.0.1]: https://github.com/bitofmind/swift-model/compare/1.0.0...1.0.1
[1.0.0]: https://github.com/bitofmind/swift-model/compare/0.14.0...1.0.0
[0.14.0]: https://github.com/bitofmind/swift-model/compare/0.13.1...0.14.0
[0.13.1]: https://github.com/bitofmind/swift-model/compare/0.13.0...0.13.1
[0.13.0]: https://github.com/bitofmind/swift-model/compare/0.12.0...0.13.0
[0.12.0]: https://github.com/bitofmind/swift-model/compare/0.11.0...0.12.0
[0.11.0]: https://github.com/bitofmind/swift-model/compare/0.10.1...0.11.0
[0.10.1]: https://github.com/bitofmind/swift-model/compare/0.10.0...0.10.1
[0.10.0]: https://github.com/bitofmind/swift-model/compare/0.9.5...0.10.0
[0.9.0]: https://github.com/bitofmind/swift-model/compare/0.8.1...0.9.0
[0.8.0]: https://github.com/bitofmind/swift-model/compare/0.7.2...0.8.0
[0.7.0]: https://github.com/bitofmind/swift-model/compare/0.6.4...0.7.0
[0.6.0]: https://github.com/bitofmind/swift-model/compare/0.5.2...0.6.0
[0.5.0]: https://github.com/bitofmind/swift-model/compare/0.4.8...0.5.0
[0.4.0]: https://github.com/bitofmind/swift-model/compare/0.3.13...0.4.0
[0.3.0]: https://github.com/bitofmind/swift-model/compare/0.2.2...0.3.0
[0.2.0]: https://github.com/bitofmind/swift-model/compare/0.1.9...0.2.0
[0.1.0]: https://github.com/bitofmind/swift-model/releases/tag/0.1.0
