### Fixed

- **Two dependency models that read each other no longer crash.** Reading each other linked them in a loop, and walking the tree then overflowed the stack: when the root went away, when a test ended, or with `observeModifications()`. Now the read that would close the loop works without a link.
