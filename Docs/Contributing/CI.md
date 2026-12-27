# CI

Contributor notes on the GitHub Actions setup (`.github/workflows/ci.yml`). Read when a CI job fails or when changing the workflow, `Package.swift` platform conditions or `scripts/ci-test`.

GitHub Actions (`.github/workflows/ci.yml`):
- **macOS** (matrix: `parallel` | `serial`): `xcode-27` (GitHub's Xcode 27 image on macOS 27; images are labelled by Xcode major, not macOS), `swift test`.
- **macOS (TSan)**: full parallel suite under `--sanitize=thread`;
  fails on ANY `WARNING: ThreadSanitizer` in the log (TSan doesn't fail the exit code itself).
  Skips the one documented-unsupported interop test
  (`testObservedStreamWithModelAccessingObservable`, which races by design in test code).
  The suite has been TSan-clean since the 2026-07-02 concurrency-audit fixes — any report is a
  regression.
- **Examples**: `xcode-27`, `scripts/test-examples`, which runs `xcodebuild test` on macOS for
  every app in `Examples/`, one after another with one shared package checkout (one job per
  app left jobs waiting for a macOS runner until GitHub cancelled them). Each example's project uses this checkout of
  SwiftModel through a local package reference and commits no `Package.resolved`, so the
  job catches library changes that break an example and upstream releases of its other
  dependencies that do.
- **Linux** (matrix: `parallel` | `serial`): `ubuntu-latest`, `swift:6.4.2` container, `scripts/ci-test` (wraps `swift test` — see below).
- **Android**: compile-only cross-compile of the `SwiftModel` library to `aarch64-unknown-linux-android28` (not the tests: the `.modelTesting` trait is left out on Android).
- **Static Linux (musl)**: compile-only build of the `SwiftModel` library with the static Linux SDK. musl's C declarations carry no nullability, so code that compiles with Glibc can fail here.
- **WASM**: build to `wasm32-unknown-wasip1` — the library on its own,
  plus `--build-tests`, which links a full test executable. The link step needs
  `OMIT_DYNAMIC_TEST_SUPPORT=1` (xctest-dynamic-overlay ≥ 1.11.0, hence the
  `from: "1.11.0"` floor): WASI has no shared libraries, and without the lever
  SwiftPM materialises the `type: .dynamic` `IssueReportingTestSupport` product
  into the test build plan regardless of platform conditions. It also needs
  `SWIFTPM_TARGET_WASI=1`, which trims the package to `SwiftModel` /
  `SwiftModelMacros` / `SwiftModelTests` — `--build-tests` builds *every* target,
  and `SwiftModelBenchmarks` doesn't compile for WASI (`DispatchTime`,
  `DispatchQueue.concurrentPerform`). Running the bundle under wasmtime is still
  open — `GlobalTickScheduler` is GCD-backed and would need a WASI-native path
  first. Until then, `scripts/wasm-smoke` is the runtime check (the job's last
  step, also runnable locally): it builds `Tests/WASMSmoke` (a small
  executable, not the suite) and runs it under wasmtime. It exists because a Swift compiler bug with key
  path indices aligned beyond a pointer made `LocalStorage<UInt64>` trap on
  wasm32 while compiling fine.

**Linux `swift test` goes through `scripts/ci-test`.** On Linux, swift-syntax's
compiler-plugin message handler intermittently logs `Internal Error:
DecodingError … Corrupted JSON … unexpected end of file` during macro expansion
(a truncated/EOF frame on the compiler ↔ macro-plugin IPC pipe). It is emitted
on essentially every Linux build — present in passing runs too — but can
occasionally make `swift test` exit non-zero even though the build compiled and
every test passed (this is how `Linux (parallel)` flaked on run 28446231009).
It's an upstream toolchain artifact, not a SwiftModel/macro-plugin bug. The
wrapper treats "build compiled + `Test run with … passed` + zero real failures"
as success and still fails hard on any genuine test/build failure — it does
**not** retry or mask real failures (a failing/flaky test, or a real build
error, still fails the job). macOS is unaffected (zero occurrences) and calls
`swift test` directly.

Both `parallel` and `serial` test modes run for macOS and Linux, with the
executor-drive as the unconditional default (no flag — see `_makeTestExecutorBox`),
and **both are now REQUIRED** (merge-blocking). Serial is the deterministic
regression gate (caught the OR-path race fixed in 497c2ab). Parallel validates
the framework's parallel-test claim; it was informational while a small
`waitUntil`-based tail flaked on the small CI runners (`testSharedDependency`, the
unsupported `testObservedStream`), but both causes are fixed (see
`Docs/Contributing/TestDeterminismHistory.md` Updates 22–24) and it has been verified
green across repeated runs. `fail-fast: false` so one mode's flake doesn't
suppress the other's signal.


`swift-tools-version` is **6.4** (since 1.6): `@Memoized` attaches a body macro to a
property, which earlier compilers reject. CI builds with Swift 6.4.2 everywhere (the
Linux container, the Android and WASM SDKs) and Xcode 27 on the `xcode-27` macOS image.
