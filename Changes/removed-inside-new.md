### Fixed

- **A removed model no longer comes back to life inside a new one.** Storing a removed model is reported and rejected, but not when it was inside a new model, as in `items.append(Group(items: [removed]))`: it was accepted and became active again. That is now reported and rejected too. Store a new model instead, or point at the removed one with `@ModelRef`.
