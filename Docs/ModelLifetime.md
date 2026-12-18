# When is a model alive?

A model goes through three states: **initial**, **anchored** and **removed**. What you can do with it depends on the state. This page answers one question: what works and what doesn't, in each state. The details live in [Models and composition](Models.md) and [Async lifetime](Lifecycle.md).

```
  MyModel()  ──── withAnchor(), or stored in ────►  anchored  ──── taken out of ────►  removed
  initial         an anchored model                 (alive)        the tree
```

`node.isAlive` is `true` only while a model is anchored. It is observed like a property, so a view or an `onChange(of:)` updates when the model is removed.

## At a glance

| | Initial | Anchored | Removed |
|---|---|---|---|
| Read a property | its value | its value | its last value, then its initial value (see [After removal](#after-removal)) |
| Write a property | applies | applies | no effect, reported |
| `node.task`, `onChange`, `Observed`, `send`, `signal` | reported | work | reported |
| Dependencies (`node.uuid`, `@ModelDependency`) | reported | resolve from its tree | resolve to what its tree used |
| `node.environment`, `node.preference`, `node.local` | defaults | from its tree | from the parents it was removed from |
| `node.memoize` | computed on every read | cached | computed on every read |
| `node.isAlive` | `false` | `true` | `false` |
| Store it in another model | anchors it there | shares it (see [Shared models](Models.md#shared-models)); with `.singleOwnership`, reported, and the second property only points at it | reported: use `@ModelRef` |

"Reported" means SwiftModel reports an issue that names the model and the property or call. In a test it is a failure; in an app it is a runtime warning. A reported write or effect has no effect.

## Initial

A model you just created, `MyModel()`, is a plain value. Set it up freely: reads and writes go straight to its state. It has no tree yet, so anything that needs one reports: starting work (`node.task`, observation, events), reading a dependency.

It becomes anchored when you call `withAnchor()` on it, or when you store it in a model that is anchored. Its `onActivate()` then runs once. A parent activates before its children, so the parent can listen to them. `onActivate()` is the place to start the model's work.

## Anchored

The model is alive: everything works. It stays anchored while it is held in an anchored tree. For a root, that means while the anchor returned by `withAnchor()` or `returningAnchor()` is kept.

## Removed

A model is removed when it is taken out of its tree: a list element deleted, an optional set to `nil`, a child replaced by a new model, or the root's anchor released. On removal:

- its `node.task`s are cancelled, and its `onCancel` handlers run;
- its `onTeardown` work starts, and each signal handler gets one final call with cause `.removed`;
- `node.isAlive` becomes `false`.

A removed model can't come back. To show it again, create a new model. Storing the removed one in a model is reported; to point at a model you don't own, use `@ModelRef`.

### After removal

Code often still holds a removed model: a SwiftUI view rendering it once more, a `Task` that finishes later, a callback. Reads keep working for a while, so that code doesn't crash or show garbage:

- **In an app,** a removed model reads its **last** values for about **2 seconds**. After that its state is reset to the values it was anchored with, which frees what the state held. A read after the reset is reported, together with how long after the removal it came: "Reading a removed `Row` model (`title`) 3.4 s after its removal". The read gets the initial value, which is almost never what the code meant.
- **In a test** (`.modelTesting`), a removed model reads its last values until the test ends, and nothing is reported. Tests don't wait on that 2-second clock.

Writes to a removed model have no effect and are reported, apart from the ones that are expected after a removal. See [Reading a model after it is removed](Lifecycle.md#reading-a-model-after-it-is-removed) for the list.

### Code that outlives a model

When code can run after the model it works on was removed, ask whether the model is still alive instead of assuming it:

| You need to | Use |
|---|---|
| Point at a model owned elsewhere (the selected, hovered or inspected item) | `@ModelRef var inspected: Segment?`, then `$inspected.alive` or `$inspected.ifAlive { … }` |
| Do something to a model only if it's still there (`onDisappear`, a delegate callback) | `model.node.ifAlive { … }` |
| Show whether it's still there, or react to its removal | `node.isAlive`, `$inspected.isAlive` |
| Finish work after the model is gone (flush, fade out) | `node.onTeardown { … }`, or `node.onSignal(…)` |

Checking `isAlive` and then acting can race a removal on another thread, so act through `ifAlive`. It skips the work if the model is gone, and silently drops a write that loses that race.

## Frozen copies

A **frozen copy** is a snapshot of a model's state at one point in time. SwiftModel makes them for state diffs, debug output (`withDebug()`) and test comparisons, so you meet them in failure messages more often than in code. A frozen copy is read-only: a write to it is reported and has no effect. It isn't alive (`node.isAlive` is `false`), and storing it in a model is reported, like storing a removed model.
