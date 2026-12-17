[← Back to README](../README.md)

## Undo and Redo

SwiftModel has built-in undo/redo via `node.trackUndo()`. Call it from `onActivate()` to register which properties participate; each change to a tracked property pushes an entry, and undoing restores the previous state as one atomic transaction.

### Setup and scope

Set a backend (`ModelUndoStack`, or any `UndoBackend`) on the `undoSystem` dependency, then track:

```swift
@Model struct EditorModel {
    var title = ""
    var body = ""

    func onActivate() {
        node.trackUndo()   // all tracked properties participate
    }
}

let stack = ModelUndoStack()
let model = EditorModel().withAnchor { $0.undoSystem.backend = stack }
stack.undo()
stack.redo()
```

Track a subset by listing paths (`node.trackUndo(\.items)`), or keep ephemeral fields like a search box out of the history by marking them `@ModelExcluded(.undo)` on the model (`trackUndo()` then skips them; a bare `@ModelExcluded` excludes the property from every system, undo included). `trackUndo(excluding:)` is deprecated in favour of the attribute; a property named in an explicit `trackUndo(\.x)` list is tracked even if it is `@ModelExcluded(.undo)`. Each model owns its own properties: a child that should be undoable calls `trackUndo` in its *own* `onActivate()`.

### Wiring to the UI

`node.undoSystem` exposes `canUndo` / `canRedo` as observable properties, so buttons enable and disable reactively:

```swift
Button { model.node.undoSystem.undo() } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
    .disabled(!model.node.undoSystem.canUndo)
    .keyboardShortcut("z", modifiers: .command)
```

To hook into the system Edit menu (Cmd-Z / Cmd-Shift-Z) on macOS and iOS, use `UndoManagerBackend` driven by SwiftUI's environment `UndoManager` instead of a standalone `ModelUndoStack`:

```swift
.task(id: undoManager.map(ObjectIdentifier.init)) {
    model.node.undoSystem.backend = undoManager.map(UndoManagerBackend.init)
}
```

The backend can be set when anchoring or later, as here, and replaced at any time. Undo history starts when a backend is set: changes made before that are not recorded. Later changes go to the current backend, `canUndo` and `canRedo` follow it, and setting `nil` stops recording.
