[← Back to README](../README.md)

## Lifetime and Asynchronous Work

A model typically performs asynchronous work — calling its dependencies, reacting to its own state changes, and listening to events. SwiftModel ties all of that to the model's lifetime: work started from a model is automatically cancelled when the model is removed from the hierarchy, with no stored `Task`, no `deinit`, and no manual cleanup.

> **Works from any thread — no `@MainActor` required.** SwiftModel synchronises every read and write through an internal lock instead of pushing model logic onto `@MainActor`, so you can touch your models from any task or queue. `@ObservedModel` handles the `@MainActor` hop SwiftUI needs for view updates, so your own model code never needs the annotation — and tests need no `await MainActor.run { }` wrappers.

### Tasks

Start lifetime-bound async work with `node.task`, much like adding `.task` to a view:

```swift
@Model struct CounterModel {
    var count = 0
    var fact: String?
    var alert: Alert?

    func factButtonTapped() {
        node.task {
            fact = try await node.factClient.fetch(count)
        } catch: { error in
            alert = Alert(message: "Couldn't load fact.", title: "Error")
        }
    }
}
```

The optional `catch:` closure handles errors from the body and runs on the same context, so writing model state from it (the idiomatic way to surface an error — store it as an alert) is safe. The non-throwing overload has no `catch:` at all. You can name a task (`node.task("fetchFact") { … }`); the name appears in Instruments and in test-exhaustion messages, and is otherwise synthesised from the call site.

### Reacting to state changes

`Observed { … }` wraps any Swift value expression in an async stream that emits whenever the result changes — not just simple property reads, but computed expressions and hierarchy queries too. It's the foundation the higher-level helpers build on:

```swift
node.forEach(Observed { count }) { count in
    isPrime = try await checkPrime(count)
}
```

`forEach` finishes handling one value before taking the next. Three common variations cover most needs:

- **`node.task(id:)`** — restart on change. Runs once on activation, then cancels and restarts each time the value changes, passing the emission-time value straight in:
  ```swift
  node.task(id: query) { query in
      results = try await node.search(query)
  } catch: { _ in }
  ```
- **`node.onChange(of:)`** — react to a *transition*. The closure receives both old and new value, for when "what it changed from" matters:
  ```swift
  node.onChange(of: isLoggedIn) { wasLoggedIn, isLoggedIn in
      if !wasLoggedIn && isLoggedIn { await fetchProfile() }
  }
  ```
- **`forEach` directly** — for chaining async operators (`.debounce`, etc.) or iterating any `AsyncSequence`:
  ```swift
  node.forEach(Observed { count }.debounce(for: .milliseconds(300)), cancelPrevious: true) { count in
      isPrime = try await checkPrime(count)
  }
  ```

The options differ per API:

- `task(id:)` always restarts on change, so it has no `cancelPrevious`. It takes `initial`, `removeDuplicates`, `coalesceUpdates`, `name` and `priority`.
- `onChange` takes `initial`, `removeDuplicates`, `coalesceUpdates` and `cancelPrevious` (plus `name` and `priority`); pass `cancelPrevious: true` for "latest wins".
- `forEach` takes `cancelPrevious` (plus `name` and `priority`). Observation options go on the sequence instead: `Observed(initial:coalesceUpdates:)`, which always removes duplicates.

#### Wait or restart

When a change arrives while the previous run is still working, a helper either **waits** or **restarts**:

| | Waits for the previous run (default) | Restarts: cancels the previous run |
|---|---|---|
| `task(id:)` | n/a | always |
| `onChange(of:)` | default | `cancelPrevious: true` |
| `forEach(_:)` | default | `cancelPrevious: true` |

**Wait** finishes the running closure, then runs the next value. Every distinct value is handled, in order; the writes in one `node.transaction { }` count as one change, and `coalesceUpdates: true` also merges rapid bursts. Use it when each change must take effect, such as saving a draft or appending to a log:

```swift
node.onChange(of: draft) { _, draft in
    await save(draft)          // the next draft is saved after this one finishes
}
```

**Restart** cancels the running closure, waits for it to unwind, then starts the new value. Use it when only the latest value matters, such as a search as you type. `task(id:)` is the restart form of `onChange`, without the old value; `onChange(of:cancelPrevious: true)` restarts too and keeps the old value.

The several-value form, `onChange(of: { (a, b) })`, passes only the new values. Passing old values too would mean wrapping a closure over a parameter pack, which the Swift compiler cannot yet build (it crashes, still in Swift 6.4). Keep the previous values in a local if you need them.

`initial` defaults to `true` on purpose, unlike SwiftUI's `onChange`: a model typically sets up `onChange` in `onActivate` to keep derived state in sync, so it needs the current value as well as later changes. Pass `initial: false` to react to changes only.

`Observed` is also usable directly as an `AsyncSequence` (`for await x in Observed { model.x }`).

#### Wait for a state

To wait once, in the middle of an async function, use `waitUntil` for a condition or `waitFor` for a value that isn't `nil`:

```swift
try await waitUntil { catalog != nil || loadFailed }
let url = try await waitFor { documentURL }   // unwrapped
```

Both return at once if the state is already there, and work inside and outside models. They see every change, so a condition that is true only briefly still ends the wait, and may be false again when your code continues. (A memoized property can skip a value that is replaced at once; read the stored properties if you need to catch those.)

When the task is cancelled they throw `CancellationError`, so the code after them doesn't run. (`for await x in Observed { … } where x { break }` just ends, and the code after it runs as if the condition held.) They have no timeout of their own: cancel the task, or wrap the call in the timeout helper you already use. A wait in a `node.task` is cancelled with its model. A wait in any other task goes on after a model it reads is removed, unless the condition includes `!model.node.isAlive`.

> Writing an `Equatable` property the value it already holds is a silent no-op — observers aren't notified. When a property *depends on* external state that changed invisibly (e.g. a mutated reference-typed backing store), call `node.touch(\.property)` to force its observers to re-evaluate.

### Memoized computed properties

`@Memoized` caches an expensive computed property. It tracks the model properties the body reads, recomputes only when one of them changes, and then notifies observers (including SwiftUI):

```swift
@Memoized var processedData: [ProcessedItem] {
    items.map(processItem)
}
```

For `Equatable` results, observers are notified only when a recompute produces a different value. The cache is keyed by the property's name, so two memoized properties never share one. `@Memoized(debug: .triggers())` prints what made it recompute (see [Debugging](Debugging.md)).

Use `node.memoize(for:)` with a key you build yourself when the value isn't a whole computed property: it depends on arguments, it is part of a larger function, or it lives in a generic helper. The key must cover every input that isn't model state: model properties read in the body are tracked, arguments are not.

```swift
func comment(for segment: Segment) -> Comment? {
    node.memoize(for: segment.id) {
        comments.first { $0.segmentID == segment.id }
    }
}
```

To recompute when something outside the model changed, read a counter in the body and increment it. The value is recomputed and observers are notified, as for any other change:

```swift
var revision = 0

@Memoized var catalog: [Item] {
    _ = revision
    return loadCatalog()
}

func catalogChanged() { revision += 1 }
```

`node.resetMemoization(for:)` is deprecated: it dropped the cache without telling observers, so a view showing the value kept the old one. The key-less `node.memoize { … }` is deprecated too. It keyed the cache by its call site, so a helper like `comment(for:)` above, called with different arguments, returned the first call's result every time.

### Cancellation

Every task is cancelled automatically when the model deactivates. For earlier or grouped cancellation, `task` and `forEach` return a `ModelCancellable`:

```swift
let task = node.task { … }
task.cancel()
```

Cancel by id, or group several operations so they cancel as a unit:

```swift
node.task { … }.cancel(for: operationID)          // tag it
node.cancelAll(for: operationID)                  // cancel the tag

node.cancellationContext(for: saveFlowID) {       // group
    node.task { await validate() }
    node.task { await upload() }
}
node.cancelAll(for: saveFlowID)                   // cancels both
```

To **cancel the previous run** — replace an ongoing operation each time a function is called — use `.cancelPrevious()` (id synthesised from the call site) or `.cancel(for: id, cancelPrevious: true)`. Nested work can join its parent's context with `.inheritCancellationContext()`, and `node.onCancel { … }` runs cleanup on cancellation. For cleanup that has to `await`, see [Signals and work that outlives a model](#signals-and-work-that-outlives-a-model).

### Signals and work that outlives a model

`onCancel` runs synchronously while the model is being torn down, so it can't `await` anything. And a `Task` started from it is invisible to tests, while `node.task` can no longer start at that point. Work that has to finish *after* the model is gone — fading out audio, flushing a last analytics batch — goes in `onTeardown`:

```swift
func onActivate() {
    let player = player                       // capture what the work needs
    let clock = node.continuousClock
    node.onTeardown {
        defer { player.stop() }               // also when cancelled
        await player.fadeOut(over: .seconds(1), on: clock)
    }
}
```

When the work should also run **on request** — flush before leaving, save before syncing — register a signal handler instead. `signal` reaches handlers like `send` reaches event listeners (by default the model and its descendants), runs them all concurrently, and returns once they're done. Every handler also gets one final call when its model is removed:

```swift
enum Lifecycle: Hashable, Sendable { case flush, leave }

// ExperienceReporter
node.onSignal(Lifecycle.flush) { cause in
    await reporter.flush(final: cause == .removed)
}

// The leaving side: announce while the tree is live, then remove.
func leave() async {
    await node.signal(Lifecycle.leave)
    experience = nil
    await node.signal(Lifecycle.flush)
}
```

The `cause` tells a handler whether its model is still live (`.requested`: use `node` as usual) or already gone (`.removed`: it can still read through `node`, but can't start anything; see below). Runs of one handler never overlap: a new request waits for the running one, or with `cancelPrevious: true` cancels it first. `once: true` runs a handler at most once in total, on the first request or on removal. Cancelling the returned `ModelCancellable` unregisters the handler. Cancelling the task that called `signal` cancels the runs that call started, so a deadline around a signal reaches the handlers.

### Reading a model after it is removed

A removed model stays readable. Its properties keep their last values (for about 2 s, or until the end of the test under `.modelTesting`, after which they read as their initial values), `memoize` computes (uncached), dependencies resolve to the values its tree used, and ancestor lookups (`mapHierarchy(for: .ancestors)`, environment values) still find the parents it was removed from, as long as those are alive. None of this reports an issue, except a property read in an app after those 2 s: it gets the initial value, almost never what the code meant, so it is reported with the time since the removal (see [When is a model alive?](ModelLifetime.md#after-removal)). It is what lets a SwiftUI view that outlives its model render once more, a memoized recompute on a live model iterate a list that still held the removed child, and teardown work read what it needs.

What a removed model can't do is start anything: tasks, `onChange`/`Observed` observation, `send`, `signal` and cancellation report an issue that names the model and says it was already removed. Those are work that outlived its model, and the report is how you find it.

Nor can it be changed: a write to a removed model has no effect, and it keeps reading its last state. Some writes after removal are expected and stay silent: the model's own work cleaning up as the removal cancels it (a `defer { isLoading = false }` in its `node.task`, its `onCancel`, its `onTeardown` and other signal handlers), a SwiftUI binding from `@ObservedModel` writing back after the model went away, and a write of the value the model already has. Any other write reports an issue. It comes from work that outlived the model, such as a `Task`, a callback or another model's task, and that work most likely meant to write to the model that replaced it.

Work the model doesn't own can legitimately arrive after its removal: a view's `onDisappear`, a KVO or delegate callback, a view's `.refreshable`. Run it in `node.ifAlive { … }`. It skips the work if the model is already removed, and drops without a report the writes that land after a removal racing it. Checking liveness yourself before writing would race a removal on another thread. It returns `nil` unless the work ran to the end with the model alive, so you can clean up what the model never received. The async version also cancels the work when the model is removed:

```swift
.onDisappear {
    model.node.ifAlive { model.clearReadyForDisplay(view: viewID) }
}
.refreshable {
    await model.node.ifAlive { await model.reload() }
}
```

To show or react to whether a model is still there, read `node.isAlive`: `true` while the model is anchored and not removed, `false` before anchoring and after removal. It is observed like a property, so a view, `Observed` or `onChange(of:)` updates when the model is removed. Use it for display and observation only, since the model can be removed right after you check; to act on the model, use `node.ifAlive`. `$property.isAlive` answers the same for a `@ModelRef` property.

A chained write such as `host.child?.value = x` is two steps: it reads `child` out of `host`, then writes into that child. If another thread replaces `child` in between, the write lands on the removed one and reports. When a child can be replaced concurrently, do the chain inside the parent's transaction, `host.node.transaction { host.child?.value = x }`, so the replacement can't land in between.

A model that was never anchored is different: it has no tree to answer from, so dependency reads and every effect report. Its plain reads don't: `node.local`, `node.environment` and `node.preference` return their defaults, and `node.memoize` is a plain computed property that calls `produce()` on every read.

### Transactions

Because models can be touched from multiple threads, group related mutations so observers never see a half-applied state:

```swift
node.transaction {
    counts.append(count)
    sum = counts.reduce(0, +)
}
```

Mutations inside the block apply atomically; observation callbacks (and `observeModifications()` emissions) are deferred until it completes. The closure is non-throwing by design — there's no rollback. `withAnimation { model.x = y }` works as expected from a SwiftUI/`@MainActor` context.

A transaction holds the model tree's lock for the whole block, so it is also the tool for deriving a value from current state and writing it back: no other write can land in between. Reads and writes on other threads, including SwiftUI view bodies, wait until it ends, so keep it short and do slow work before it.

### Observing modifications

`observeModifications()` emits whenever *anything* in a model or its subtree changes, without naming a property — ideal for cross-cutting concerns like dirty tracking or debounced autosave:

```swift
func onActivate() {
    node.task {
        for await _ in observeModifications(kinds: .properties).debounce(for: .seconds(2)) {
            await autosave()
        }
    }
}
```

`observeModifications()` is a method on the model, not on `node`, so a parent or a view can observe a child: `child.observeModifications()`. `node` is for a model's own implementation.

The stream can be narrowed by **scope** (`.self`, `.children`, `.descendants`), by **kind** (`.properties`, `.environment`, `.preferences`, `.parentRelationship`), or by a `where:` model-type predicate; marking a volatile property `@ModelExcluded(.modifications)` (or a storage key `excluded: .modifications`) keeps it from triggering it (`node.excludeFromModifications` is deprecated in favour of the attribute). A single `node.transaction` produces a single emission.

### Combine integration

If your project uses Combine, `node.onReceive(_:)` subscribes to any publisher for the model's lifetime (cancelled on deactivation):

```swift
node.onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
    refresh()
}
```

### Configuring activation from the outside

Two modifiers let a *caller* attach behaviour to a model without editing its source — useful for previews, tests, and cross-cutting concerns like logging:

- **`withSetup`** runs *before* `onActivate()`, so the model's own activation can see what you configure (e.g. an environment flag a child reads on activation):
  ```swift
  MyModel().withSetup { $0.node.environment.isEditorMode = true }.withAnchor()
  ```
- **`withActivation`** runs *after* `onActivate()`, on the live model — so you can start tasks and register observers tied to its lifetime:
  ```swift
  // Inject a logging observer at the call site without touching onActivate.
  model.withActivation { m in
      m.node.forEach(Observed { m.isSearching }) { logger.info("searching: \($0)") }
  }
  ```

Both are additive (multiple calls run in declaration order) and only fire when the model is anchored.

## Undo and Redo

`node.trackUndo()` and `UndoManager` integration are covered in the **[Undo and Redo](Undo.md)** guide.

## Debugging

`node.debug()` and `Observed(debug:)` for tracing state changes are covered in the **[Debugging](Debugging.md)** guide.
