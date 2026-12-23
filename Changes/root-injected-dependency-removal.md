### Fixed

- **With `.singleOwnership`, a dependency model injected at the root is removed with the root.** A model set with `withAnchor { $0.service = Service() }` or `returningAnchor { … }` was never removed when the anchor went away, so a long-running `node.task` or `node.forEach` of it was never cancelled, and it kept the model and all of the tree's dependencies in memory. Now it is removed and its tasks are cancelled with the root, as without the option.
