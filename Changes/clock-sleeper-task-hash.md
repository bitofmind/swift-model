### Added

- **`TestClockSleeper(taskHash:)`, so a clock can conform to `SteppableTestClock` without its module importing SwiftModel.** The clock stores `withUnsafeCurrentTask { $0?.hashValue }` with each sleep, and the conformance, in a test-support module, makes the sleeper from it.
