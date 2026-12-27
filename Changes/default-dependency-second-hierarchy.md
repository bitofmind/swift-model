### Fixed

- **A default dependency model activates in every hierarchy under `.singleOwnership`.** When
  two anchored hierarchies used the same default dependency model (`liveValue` or
  `testValue`) at the same time, the second one's instance never got its `onActivate()`:
  no tasks or observations ran, though its state could be read and written.
