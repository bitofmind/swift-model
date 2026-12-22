### Added

- **`SWIFT_MODEL_TEST_ALLOWANCE`, for tests with a time limit from outside.** xcodebuild can end a test that runs too long, and then nothing says where it was stuck. Set this to the same number of seconds and SwiftModel fails the test 10 seconds before the limit, with an explanation. See "Tests that hang" in the Testing guide.

### Changed

- **A deadlocked test fails after 30 seconds instead of 5 minutes, and a timeout says where the test was.** A task blocking its thread used to count as busy for as long as it hung. Now it only counts while it uses the CPU. Every `[TRAIT timeout]` names the `expect`, `require`, `settle` or `waitUntil` the test was waiting in, and any model task that is blocked. A task that deliberately blocks its thread for more than 30 seconds without using the CPU now fails the test.
