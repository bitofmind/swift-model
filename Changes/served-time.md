### Changed

- **Test limits adapt to a busy machine by themselves.** "Nothing happened for 30 seconds", and the quiet time before an unmet `expect` fails, now count only while the machine gives the test its turns. An overloaded machine gets longer, and a test that is stuck still fails quickly on an idle one. `SWIFT_MODEL_TIMEOUT_SCALE` still works, but try without it.

### Fixed

- **A test that opens many `withModelTesting` scopes one after the other could time out as doing nothing.** The work in the inner scopes now counts as progress of the test around them.
