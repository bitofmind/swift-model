### Fixed

- **Replacing a child model while its parent was being removed could crash.** When one task assigned a child-model property just as another removed the model holding it, debug builds stopped in `AnyContext.removeChild`. Release builds carried on, but attached the new child to a model that was already gone. Such a write now has no effect, like any other write to a removed model.
