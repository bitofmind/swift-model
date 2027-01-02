### Fixed

- **An observer could keep an outdated memoized value.** If a dependency changed and quickly changed back, an observer that read the memoized value in between was not told about the change back, and kept the value in between until the next change. 1.15.4 made this more likely.
- **Adding a new model inside a `node.transaction` no longer reports a change of its parent.** 1.15.4 sent this extra notification to `observeModifications()` and other observers of any change; outside a transaction, and before 1.15.4, there was none.
