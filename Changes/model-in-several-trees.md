### Fixed

- A model used by several trees, such as a dependency's `static let testValue` or a store that
  two tests inject, has live children in each. In the second tree the models it held were still
  those of the first: writes to them were refused, or, with both trees alive at once, reached
  the other tree and could deadlock.
- A model held by such a model keeps the `withDependencies` it was made with in every tree, not
  only in the first.
- Two models that inject the same dependency model share it also when that model is in use in
  another tree at the time, such as in a test running at once.
