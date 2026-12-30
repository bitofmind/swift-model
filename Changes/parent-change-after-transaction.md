### Fixed

- **Moving or removing a model inside a `node.transaction` could deadlock.** An observer with `coalesceUpdates: false`, or a `waitUntil`, that reads the model's environment or parents was evaluated inside the transaction, while it held the tree's lock. If another thread evaluated the same observer at that moment, the two waited for each other for good. The observer now updates when the transaction has ended, as it does for a property.
