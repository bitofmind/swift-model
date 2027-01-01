### Fixed

- **A memoized value could go back to an older one for a moment.** If a dependency changed twice in quick succession, a read could return the new value, and the next read the one before it, until the background re-evaluation caught up. The older result no longer replaces a newer one, and observers are told about the newer one.
