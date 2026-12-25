### Fixed

- **Storing a model inside itself no longer crashes.** A write that would make a model hold itself, directly or through other models (a parent stored in its own child, or two siblings stored in each other), overflowed the stack. It is now reported as an issue and leaves the property as it was. To point back at a parent, use `@ModelRef`.
