[← Back to README](../README.md)

# Migrating to 2.0

Most of 2.0 can be prepared on the latest 1.x, one step at a time, with your app working throughout. The code changes are mostly renames. Three changes compile without a word and behave differently, so give them your attention:

- [Every model has one owner](#every-model-has-one-owner)
- [Observers see every change](#observers-see-every-change)
- [A removed model stays removed](#a-removed-model-stays-removed)

The Swift version (6.4) and the platforms you can deploy to are the same as in 1.15. The systems model tests run on are not: see [Tests](#tests).

## Prepare on 1.x

1. Update to the latest 1.x and fix every deprecation warning from SwiftModel. Everything deprecated there is gone in 2.0; the [table below](#removed-api) lists the replacements.
2. Run your tests and your app with the environment variable `SWIFT_MODEL_OWNERSHIP=audit`. It changes nothing and logs, to standard error, each place 2.0 will treat differently. Fix every model held by two properties or stored from another tree. The lines about dependency models only need a check that [the new placement](#every-model-has-one-owner) suits you. Then run with `SWIFT_MODEL_OWNERSHIP=single` to get 2.0's ownership rules.
3. Fix the tests that `.racyReads` warns about. In 2.0 they fail.

With `xcodebuild test`, put `TEST_RUNNER_` before the name of a variable to pass it to the tests: `TEST_RUNNER_SWIFT_MODEL_OWNERSHIP=single`.

Then update to 2.0, remove `.singleOwnership` from your anchors, and look for [observers with expensive closures](#observers-see-every-change).

## Every model has one owner

The property that first holds a model owns it: it keeps the model alive and decides its place in the hierarchy. In 1.x a model could be shared by several properties and lived until the last one let go of it.

In 2.0, storing it in a second property is reported as an issue that names both places. A test fails; an app logs a runtime warning and carries on. The second property then only points at the model, so **when the owner removes the model, it is removed**, even if the second property still holds it.

**A property that only points at a model** (selected, hovered, inspected) becomes a `@ModelRef`:

```swift
@Model struct EditorModel {
    var segments: [SegmentModel] = []          // the owner
    @ModelRef var selected: SegmentModel?      // was: var selected: SegmentModel?
}
```

Read `$selected.alive` where it matters whether the model is still there. See [Referencing models owned elsewhere](Models.md#referencing-models-owned-elsewhere).

**A model that moves** is added to its new place and removed from the old one inside one transaction:

```swift
node.transaction {
    done.append(item)
    todo.removeAll { $0.id == item.id }
}
```

**A model used by two anchored trees** is owned by one of them. Give the other a `ModelRef` to it. See [Models as dependencies](Dependencies.md#models-as-dependencies).

**Dependency models** are never children of the models that read them. A default one sits at the root and takes the root's dependencies, wherever it is read first. One injected with `withDependencies` sits at the injecting model's parent and lives as long as the injecting model.

`node.isUniquelyReferenced` is gone, since it would always be `true`. `ModelOption.singleOwnership` does nothing and is deprecated.

## Observers see every change

`onChange(of:)`, `Observed` and `task(id:)` used to merge rapid changes. Which ones were merged depended on timing, and a value that went from A to B and back to A was often not seen at all. In 2.0 they deliver every change, unless you pass `coalesceUpdates: true`.

What to look for:

- **Handlers run more often.** A handler that counted on being called once for a burst of writes is called once for each. Put writes that belong together in one `node.transaction { }`: they count as one change.
- **The closure that reads the value runs on every write, on the thread that writes.** That is cheap for a property or two. It is not for a closure that walks a large collection, and a loop that writes to every element then runs it once per element.
- **A memoized value read by such an observer recomputes on every write.** One read only by views, or by observers that merge, still merges.

Merging should be the exception. Use it where the closure is expensive and only the latest value matters:

```swift
node.forEach(Observed(coalesceUpdates: true) { items.reduce(0) { $0 + $1.price } }) { total in
    updateSummary(total)
}
```

Don't add it everywhere to get the old behavior back: observers that need every change would go on missing some. Measure the interactions that write a lot, and change the observers that show up. On 1.x you can try an observer with `coalesceUpdates: false`.

## A removed model stays removed

In 1.x, anchoring a model value again after its tree was gone brought the old model back to life, so a task or handle left from the first tree could write to the second. In 2.0 you get a new live model, with the initial state.

You notice it if you keep a model outside the tree and use it in several trees one after another, such as a dependency's `static let testValue` or a root kept in a constant. The value you kept still points at the removed model, and a write through it is reported. Read the live one from the tree: from `$0[Store.self]` in `withDependencies`, or from the model that injects it.

## Tests

**Racy reads fail.** A test that reads a value while the model is still working, and the model then changes that value, passes or fails by timing. `.racyReads` warned about it in 1.x and fails the test in 2.0. Let the test wait for the value:

```swift
model.loadTapped()
#expect(model.items.count == 3)           // racy: fails in 2.0
await expect { model.items.count == 3 }   // waits for it
```

The same goes for a value you read to compare with later. Wait until it is what you expect before you read it:

```swift
await expect { model.tapCount == 1 }
let before = model.tapCount
```

If there are many, `SWIFT_MODEL_DIAGNOSTICS=-racyReads` turns the check off for a whole run while you work through them. For a test that reads while the model works on purpose, such as a loop that polls a value, use `.modelTesting(diagnostics: .removing(.racyReads))`. See [Reads that race the model](Testing.md#reads-that-race-the-model).

**Model tests need macOS 15, iOS 18, tvOS 18 or watchOS 11 to run**, or Linux. On older systems, and on WASM, each one fails with a message saying so. Your deployment targets don't change: run the tests on a newer simulator.

**`ModelTester` is internal.** Use `@Test(.modelTesting)`.

## Removed API

| Removed | Use instead |
|---|---|
| `Cancellable` | `ModelCancellable` |
| `cancelInFlight()`, `cancel(for:cancelInFlight:)` | `cancelPrevious()`, `cancel(for:cancelPrevious:)` |
| `node.event(…)` | `node.events(…)` |
| `node.memoize { … }` without a key | [`@Memoized`](Lifecycle.md#memoized-computed-properties), or `node.memoize(for:)` with a key built from the arguments |
| `node.resetMemoization(for:)` | read a counter in the body and increment it |
| `node.preference.x = value` | `node.setPreference(\.x, value)` |
| `node.excludeFromModifications(…)` | `@ModelExcluded(.modifications)` on the property |
| `node.trackUndo(excluding:)` | `@ModelExcluded(.undo)` on the property, and `node.trackUndo()` |
| Setting `undoSystem.canUndo` or `canRedo` | nothing: they follow the backend |
| `ContextStorage`, `StoragePropagation` | `LocalStorage`, `EnvironmentStorage`, `PreferenceStorage` |
| `withAnchor(function:)`, `returningAnchor(function:)` | the same call without `function:` |
| `.modelTesting(.off)`, `withModelTesting(.off)` | `.modelTesting(exhaustivity: .off)`, `withModelTesting(exhaustivity: .off)` |
| `nanosPerSecond` | a `Duration` |
| `node.isUniquelyReferenced` | nothing: every model has one owner |
| `ModelContext`, `ModelContextAccess`, `ModelContextUpdate`, `ModelVisitor`, `ContainerVisitor` | nothing: they are for generated code |
| `SWIFT_MODEL_OWNERSHIP`, `SWIFT_MODEL_OWNERSHIP_LOG` | nothing: single ownership is always on |

**No deprecation warning tells you about this one:** a type of your own that conforms to `ModelCancellable` must rename its method `cancel(for:cancelInFlight:)` to `cancel(for:cancelPrevious:)`.
