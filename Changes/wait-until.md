### Added

- **`waitUntil { }` and `waitFor { }` wait for model state.** `try await waitUntil { isReady }` waits for a condition, and `let url = try await waitFor { documentURL }` waits for a value that isn't `nil` and returns it. Both work inside and outside models, see every change to stored properties, and throw `CancellationError` when the task is cancelled, so the code after them never runs by mistake.
