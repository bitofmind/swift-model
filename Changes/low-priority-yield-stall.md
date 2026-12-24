### Fixed

- **A `.modelTesting` test could stand still in `TestClock.advance` on a busy Mac.** `advance` awaits a series of background-priority tasks. When one of them yielded before the test had started to await it, it was left on a queue that a busy machine can leave without a thread for over a minute, and the test failed with `[TRAIT timeout] … did nothing for 30.0 s`. Such tasks now run at default priority in a test.
