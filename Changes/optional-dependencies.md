### Fixed

- **A dependency with an optional type can be read.** `node.apiKey` and `@ModelDependency(\.apiKey) var apiKey: String?` always returned `nil`, whatever the dependency's default or override.

### Documentation

- **How to use one live model from two anchored roots.** Injecting the same model gives each root its own instance; a `@ModelRef`, or a dependency holding a `ModelRef`, points at the live one.
