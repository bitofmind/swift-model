### Added

- **`advance(by:)` for every `SteppableTestClock`, not only `ModelTestClock`.** Your own test clock can now write `await clock.advance(by: 1)` instead of `await clock.advance(to: clock.now.addingTimeInterval(1))`. It takes a `TimeInterval` when the clock's time is a `Date`, and the time's `Duration` when it is an `InstantProtocol`. If your clock already has an `advance(by:)` of its own, that one is still called until you remove it.

### Changed

- **`SteppableTestClock` requires `now`.** A conforming clock that has no `now` property must add one.
