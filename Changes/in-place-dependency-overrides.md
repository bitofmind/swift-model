### Fixed

- **Changing a dependency model in place stays in the tree being configured.** `withDependencies { $0.store.value = 5 }` wrote into the shared `static let` default (or into a live model of another tree, or an ancestor's override). In tests, the first such change became the default for every later test in the process, and once a test had used the model, later changes of this kind were ignored. The change now goes to a copy that overrides the dependency for that tree or child. If you set `$0.store = myStore` first, changes still go to `myStore`.
