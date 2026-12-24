### Fixed

- **A rejected write no longer breaks the new models in it.** Storing a removed model in a collection or container property is reported and the property keeps its value, but the new models in the same write were already registered as children. The next write then removed them, or stored them without running `onActivate()`. Now the whole value is checked before any of its models is registered, so they can be stored again.
