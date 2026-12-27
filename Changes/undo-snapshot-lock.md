### Fixed

- **Undo copies live models under their tree's lock.** With undo tracking on, a child model's state was copied without it, so a write from another thread at that moment could crash the app or put a half-written value in the undo stack. Found by reading the code, not from a reported crash.
