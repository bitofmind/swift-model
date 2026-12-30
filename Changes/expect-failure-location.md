### Fixed

- **A failed `expect(condition)` or `settle(condition)` is reported in the test.** Without a block, the failure pointed to a line inside SwiftModel's own `ModelTestingTrait.swift`. It now points to the call, or to the `line:` passed to it.
