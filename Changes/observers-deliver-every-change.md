### Changed

- **`onChange`, `Observed` and `task(id:)` deliver every change by default.** Rapid changes used to be merged, and which ones depended on timing: a value going from A to B and back to A was often not seen at all. The closure that reads the value now runs on each write, on the writing thread. The writes in one `node.transaction { }` still count as one change. Pass `coalesceUpdates: true` for the old behavior.
- **A memoized value read by such an observer recomputes on every write**, so the observer sees each change. Read only by views or by merging observers, it merges as before.

### Performance

- An observer that doesn't merge changes evaluates its value once per transaction instead of once per write in it.
