### Fixed

- **The library compiles for static Linux (musl) again.** 1.14.0 failed there with `value of optional type 'pthread_t?' must be unwrapped`. CI now builds the library with the static Linux SDK too.
