[← Back to README](../README.md)

## Models and Composition

Models are the central building block in SwiftModel. A model declares its state together with the operations on it, and composes with other models to form a hierarchy that propagates dependencies and events. Apply the `@Model` macro to a struct to set it up for composition and observation tracking:

```swift
import SwiftModel

@Model struct CountModel {
    var count = 0

    func decrementTapped() { count -= 1 }
    func incrementTapped() { count += 1 }
}
```

> **`@Model` structs behave like SwiftUI's `@State`.** The struct is a lightweight handle into a reference-counted backing store; `count += 1` writes through a context pointer to that store rather than mutating the struct. This is why setters are non-mutating (you can write to a `let model`) and why `[weak self]` is both unnecessary and rejected by the compiler. The hybrid is intentional: value semantics make snapshots, diffing, and undo trivial (a snapshot is a cheap struct copy), while reference semantics handle shared mutable state and any-thread mutation without `@MainActor`. See [Lifetime and Asynchronous Work](Lifecycle.md) for the threading model.

### No retain cycles — a structural guarantee

Because models are structs, the **compiler** makes retain cycles impossible: you can't take a `weak` reference to a struct, so `[weak self]` is a compile error rather than a discipline. Strong ownership lives in the hierarchy (parent → child); closures capture a context pointer, not a strong object reference. So you can freely store callbacks and capture `self` without risk:

```swift
@Model struct RecordMeetingModel {
    let onSave: @Sendable (String) -> Void
    let onDiscard: @Sendable () -> Void
}

@Model struct AppModel {
    var recording: RecordMeetingModel? = nil

    func startRecording() {
        recording = RecordMeetingModel(
            onSave: { transcript in self.saveTranscript(transcript) },  // safe — no retain cycle
            onDiscard: { self.recording = nil }                         // safe — no retain cycle
        )
    }
}
```

This is categorically stronger than reference-type architectures — a plain `@Observable` view model, an `ObservableObject`, any class-based store — where avoiding cycles relies on `[weak self]` discipline in every closure.

### Composition

Models compose as inline children, optionals, or collections:

```swift
@Model struct AppModel {
    var counters: [CounterRowModel] = []
    var factPrompt: FactPromptModel? = nil

    var sum: Int { counters.reduce(0) { $0 + $1.counter.count } }
}
```

> Each model has an identity and conforms to `Identifiable` (with a generated `id` unless you override it), which is how models are tracked in arrays. An [`IdentifiedArray`](https://github.com/pointfreeco/swift-identified-collections) is often safer than a plain array.

For SwiftModel to discover composed models, any container holding them must conform to `ModelContainer`. `@Model` provides this automatically; for your own enums and structs that nest models, use the `@ModelContainer` macro:

```swift
@ModelContainer enum Path {
    case detail(StandupDetail)
    case meeting(Meeting, standup: Standup)
}
```

It works on structs too, which makes reusable wrappers (a generic paginated list, say) transparent to the hierarchy — SwiftModel traverses into their model-typed properties for activation, observation, and event propagation.

A child can also be stored behind a protocol, which lets a module plug in a model the parent's module doesn't know. Declare the protocol as refining `Model` and store it as `any P` or `(any P)?`:

```swift
public protocol Overlay: Model {
    var dim: Double { get }
}

@Model public struct Screen {
    public var overlay: (any Overlay)? = nil   // set by a downstream module
    var dim: Double { overlay?.dim ?? 0 }
}
```

Whatever model the property holds at runtime is a full child: it is anchored, activated, observed and undoable, its events reach the parent, and replacing or clearing it removes the previous one. The same holds for `@ModelContainer` enum case payloads and struct fields typed `any P`. This needs the `any` spelled in the declared type. Collections work too: `[any P]`, `[(any P)?]` and `[Key: any P]` (any `MutableCollection`, and `Dictionary`) hold their models as children. A write to one costs about twice what it costs for a collection of a concrete model type, since each element is opened at runtime.

### Anchoring and lifetime

A model is backed by a behind-the-scenes *context* holding its shared state, hierarchy relationships, and overridden dependencies. The context is held *weakly* by the model (this is what avoids cycles with callback closures); a model holds *strong* references to its children, but something has to anchor the root. That's `withAnchor()`:

```swift
struct MyApp: App {
    let model = AppModel().withAnchor()
    var body: some Scene {
        WindowGroup { AppView(model: model) }
    }
}
```

For a view created at most once you can anchor inline (`CounterView(model: CounterModel().withAnchor())`), and `returningAnchor()` hands back the model and anchor separately when you need to control the lifetime explicitly:

```swift
let (model, anchor) = AppModel().returningAnchor()
```

A model starts in an *initial* state, becomes *anchored* when added to an anchored hierarchy, and is *removed* when taken out of it. (It can also be snapshotted into an immutable *frozen* copy, used for state diffs and test comparisons.) [When is a model alive?](ModelLifetime.md) lists what works in each state.

### Activation

`onActivate()` is called once a model becomes part of an anchored hierarchy — the place to populate state from dependencies and set up listeners on child events and changes. Parents always activate before their children (so a parent can listen to its children); deactivation cancels a model's own work before its children's.

```swift
func onActivate() {
    if standup.attendees.isEmpty {
        standup.attendees.append(Attendee(id: .init(node.uuid())))
    }
}
```

You can also compose activation from the outside with `withActivation` (runs after `onActivate()`) and `withSetup` (runs before it) — handy for tests and previews. Both are covered in [Lifetime and Asynchronous Work](Lifecycle.md).

### Referencing models owned elsewhere

Storing a model in a property makes that property its **owner**: the model is placed under it in the hierarchy, takes its dependencies and environment from there, and lives as long as it is held. State that only *points at* a model that lives somewhere else (the hovered, selected or inspected item) should not own it. Mark it `@ModelRef`:

```swift
@Model struct HoverState {
    @ModelRef var hovered: (any EditableItem)?
    @ModelRef var inspected: SegmentModel?
    @ModelRef var selection: [SegmentModel] = []
}

hover.inspected = segment          // a reference; `segment` keeps its owner
hover.inspected?.title             // reads (and writes) the segment itself
```

A reference never anchors the model, never keeps it alive and never changes its place in the hierarchy. When the segment's owner removes it, it is removed, even while `hover.inspected` still points at it. The property itself stays observed: views and tests see it change like any other property, and reads through it are observed on the model they reach.

`$inspected` is the reference itself, a `ModelRef`:

- `$inspected.isAlive` is `true` while the model is anchored and not removed. It is observable, so a view updates when the model is removed.
- `$inspected.alive` is the model while it is alive, otherwise `nil`. For a collection, the elements still alive.
- `$inspected.ifAlive { segment in … }` runs only while the model is alive, with the same rules as `node.ifAlive`: a write that lands on a model removed meanwhile, on another thread, is dropped silently, and the result is `nil` if it was removed before the closure finished. Prefer it over checking `isAlive` first, which can change right after you check it.

A removed model still reads its last state for a while after its removal, then its initial values, so use `alive` or `ifAlive` rather than the plain value when it matters whether the model is still there. A reference to a model nothing owns yet becomes alive once an owner anchors it.

The owner can be in another anchored root: pass the live model in, and reads, writes and observation reach that same instance. It is removed when its own root goes away, whatever the other root does.

`@ModelRef` also works in plain structs, where it is plain storage. Where an attribute cannot go, use the type: an enum payload `case segment(ModelRef<SegmentModel>)`, a dictionary value, a tuple. References compare and hash by the identity of the models they point at, not by their state.

### Shared models

A model usually lives at one place in the hierarchy, but the same *instance* can live at several points at once. Unlike approaches that synchronise a copied *value* across consumers, a shared SwiftModel model is a single live instance — it keeps its full lifecycle, runs `onActivate()` once, and sends/receives events once (emissions and deliveries are coalesced across its locations). It's activated on first anchoring and deactivated when its last reference is removed, inheriting the dependencies of its initial entry point.

`node.isUniquelyReferenced` is `true` when a model has exactly one owner and `false` when shared. It participates in observation like any property, so you can drive logic from it — react with `onChange(of:)`, restart a `task(id:)` on it, or fold it into a computed property:

```swift
func onActivate() {
    node.onChange(of: node.isUniquelyReferenced) { _, isExclusive in
        isEditable = isExclusive
    }
}
```

#### Preparing for single ownership

SwiftModel 2.0 gives every model one owner. Only the property that holds it keeps it alive and decides its place in the hierarchy; every other place points at it with [`@ModelRef`](#referencing-models-owned-elsewhere). To find the places in your code that 2.0 will treat differently, run your app or tests with the environment variable `SWIFT_MODEL_OWNERSHIP=audit`. It changes nothing and fails no test. It logs to standard error, once each:

- a model held by two or more properties once a write (or the `node.transaction` it is part of) completes,
- a model anchored in one tree stored in a property of another,
- a default dependency model (`liveValue`/`testValue`) first read below a `withDependencies` override, so its own dependencies come from that reader rather than the root,
- one dependency-model instance injected at two models, or a model held by a property that is also injected as a dependency.

To collect findings from several test processes, set `SWIFT_MODEL_OWNERSHIP_LOG=<path>` instead: each finding is appended to that file as one tab-separated line.

To try single ownership itself, anchor with the `.singleOwnership` option:

```swift
let app = AppModel().withAnchor(options: .singleOwnership)
```

Each model's owner is then the property that first holds it. A model stored in a second owning property, or a model from another anchored tree stored in this one, is reported as an issue naming the places: it fails a test, and shows as a runtime warning in an app, once per anchored tree. That second property keeps the same live model but only points at it, like `@ModelRef`: when the owner removes the model, it is removed. To move a model, add it to its new place and remove it from the old one, in either order, inside one `node.transaction`. Dependency models are never children of the models that read them: a default one sits at the root and takes the root's dependencies, wherever it is read first; one injected with `withDependencies` sits at the injecting model's parent, takes the dependencies of that parent and of the `withDependencies` layers up to and including its own, and lives as long as that model. One instance injected in several models in one change (one anchoring or one write) sits where they meet, takes the dependencies there, and lives while any of them is there (reading a dependency one of them overrides is reported, since it doesn't see that override); injecting an instance that is already live only refers to it, and so does a property that stores a dependency model. `SWIFT_MODEL_OWNERSHIP=single` turns the option on for every tree in the process, for example for a whole test run, and also logs the other findings above.

## SwiftUI Integration

Where plain SwiftUI uses `ObservableObject` + `@ObservedObject`, SwiftModel uses `@Model` + `@ObservedModel`. Accessing child models and derived properties works the way you'd expect:

```swift
struct AppView: View {
    @ObservedModel var model: AppModel

    var body: some View {
        List {
            Text("Sum: \(model.sum)")
            ForEach(model.counters) { row in CounterRowView(model: row) }
        }
    }
}
```

> `@ObservedModel` triggers a view update only when a property the view actually reads changes — unlike `@ObservedObject`, which re-renders on any `@Published` change.

It also vends bindings to model properties (`$model.count`) for use with `Stepper`, `TextField`, and the rest.

### How a view observes a model

A view must read a model through `@ObservedModel` or inside a `ModelScope` to update when the model changes. On iOS 17+ (macOS 14+) SwiftUI observes any model read in a view's `body`, so a plain `let model: AppModel` works there too. On iOS 14–16 it doesn't:

- A view observes reads of a model it holds as `@ObservedModel`, and reads of every model reached through it (`model.counters`, `model.child`).
- A model reached through an `@ObservedModel` keeps that view's observation when you pass it to a plain child view. The child's reads still update the UI, but they invalidate the ancestor view that holds the `@ObservedModel`, which re-renders the whole subtree. Give the child its own `@ObservedModel` (or a `ModelScope`) to update only the child.
- A model that never passes through an `@ObservedModel` or a `ModelScope`, such as one created in `App` and passed down as a plain property, is not observed at all: its changes show only when something else makes the view re-render.

So, to work on every supported OS, declare models in views as `@ObservedModel`, and use `ModelScope` where a plain property is deliberate (see below).

### ModelScope

`ModelScope` confines observation to its content, so only that sub-tree re-renders when its reads change — rather than the whole enclosing view:

```swift
struct TrackView: View {
    var segment: SegmentModel  // no @ObservedModel — view stays stable

    var body: some View {
        baseTrackView.overlay {
            ModelScope {  // only this re-renders when isHovering changes
                if segment.isHovering { HoverOverlay() }
            }
        }
    }
}
```

On iOS 17+ it's a transparent pass-through (the platform already scopes observation per view). On iOS 16 it additionally fixes model reads inside lazy `@ViewBuilder` closures (`.sheet`, `.popover`, `NavigationStack` destinations) that otherwise wouldn't be observed.

## Debugging

See **[Debugging](Debugging.md)** for `withDebug()`, trigger tracing, and the `DebugOptions` shared by `memoize`, `Observed`, and view-side hooks.
