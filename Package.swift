// swift-tools-version:6.4
// Swift 6.4 is the minimum since 1.6 (`@Memoized` needs a body macro on a property, which
// earlier compilers reject). The `swift(>=6.3)` / `compiler(>=6.4)` gates below are now
// always true and can be folded in a follow-up.
// Bumped from 6.0 to 6.1 for the `traits:` parameter on `.package(...)`, used by
// swift-custom-dump below (unconditionally) and swift-dependencies (only on
// `swift(>=6.3)` — see the gate further down). swift-dependencies can't take an
// unconditional `traits:` override: it still ships a `Package@swift-6.0.swift`
// shadow manifest that SE-0152 selects on toolchains < 6.3 over the traits-aware
// `Package.swift`, and that shadow declares no traits — so a `traits:` override
// against it is a hard error.
import Foundation
import PackageDescription
import CompilerPluginSupport

// Build the `swift-dependencies` package dependency separately so the
// `#if swift(>=6.3)` directive sits at statement scope. PackageDescription's
// array-literal parser does NOT accept `#if` directives between elements —
// the CI manifest compile errors with "expected expression in container
// literal" when we try.
//
// We'd like to disable the default-on `CombineSchedulers` trait — its
// transitive `combine-schedulers` dep uses `pthread_mutex_destroy`, which is
// unavailable in the WASI SDK and breaks the WASM build. Setting
// `traits: ["Foundation", "Clocks"]` does that — but only on toolchains that
// pick swift-dependencies' tools-version-6.3 `Package.swift` (which declares
// `traits`). Per SE-0152, toolchains < 6.3 instead pick the
// `Package@swift-6.0.swift` shadow manifest, which declares no traits — and
// SwiftPM errors out when a consumer sets traits on a package whose selected
// manifest declares none.
//
// Concretely: macOS CI (Xcode 26.3 → Swift 6.2) picks the shadow and would
// error; Linux / Android / WASM CI (swift:6.3.0 container) pick the
// trait-aware manifest. Gate the `traits:` parameter on `swift(>=6.3)` so we
// only request traits where the selected manifest actually declares them.
// On older toolchains we fall back to default traits — CombineSchedulers is
// pulled in, which is harmless on macOS/iOS (the dep builds fine there).
// The WASM job uses 6.3, so it still gets the trait-gated,
// CombineSchedulers-free tree.
//
// swift-dependencies 1.13.0 shipped the trait-aware manifest (PR #406), so we
// now pin a tagged release instead of `main`. The `#if swift(>=6.3)` gate must
// stay, though: 1.13.0 STILL ships the `Package@swift-6.0.swift` shadow
// manifest (no traits, unconditional CombineSchedulers), which SE-0152 selects
// on toolchains < 6.3 — setting `traits:` against that manifest is a hard
// error. Retire this `#if` only once swift-dependencies drops the shadow
// manifest and cuts a tag without it.
#if swift(>=6.3)
let swiftDependenciesPackage: Package.Dependency = .package(
    url: "https://github.com/pointfreeco/swift-dependencies",
    from: "1.13.0",
    traits: ["Foundation", "Clocks"]
)
#else
let swiftDependenciesPackage: Package.Dependency = .package(
    url: "https://github.com/pointfreeco/swift-dependencies",
    from: "1.13.0"
)
#endif

// ── IssueReporting: ONE package identity per toolchain ──────────────────────
// pointfreeco split `xctest-dynamic-overlay` into `swift-issue-reporting` (the
// real `IssueReporting` module, 2.x) and kept `xctest-dynamic-overlay` as a
// compatibility shim. Their libraries select the URL by tools version (SE-0152
// versioned manifests): toolchains < 6.4 pick `Package@swift-6.3.swift` & co.,
// which declare `xctest-dynamic-overlay` (whose own < 6.4 manifest vends the
// `IssueReporting` module directly); 6.4+ picks `Package.swift`, which declares
// `swift-issue-reporting` from 2.1.0 — and `xctest-dynamic-overlay` 1.13's 6.4
// manifest is then a thin wrapper (`_IssueReporting` → swift-issue-reporting's
// `IssueReporting`) vending a product ALSO named `IssueReporting`.
//
// A consumer must declare the SAME identity the toolchain makes the pointfree
// graph use, or the graph carries both:
//   • 6.4+ (Xcode 27): declaring `xctest-dynamic-overlay` puts two packages
//     vending a product named `IssueReporting` in the graph. SwiftPM tolerates
//     that for static linking (the module names differ), but an Xcode app
//     target that embeds package products as dynamic frameworks names the
//     framework after the PRODUCT, so both packages produce
//     `IssueReporting_…_PackageProduct.framework` → "Multiple commands
//     produce". This is what broke parallel-phoenix-apple's nightly on
//     2026-09-14: every other declarer had moved, and 1.0.19's unconditional
//     `xctest-dynamic-overlay` alone kept the second identity alive.
//   • < 6.4 (e.g. the swift-6.3-RELEASE toolchain on Android/WASM lanes):
//     declaring `swift-issue-reporting` puts two MODULES named `IssueReporting`
//     in the graph (2.1.0's + the shim's real one), which SwiftPM rejects.
// Hence the toolchain switch, mirroring pointfree's own manifests. `compiler()`
// rather than `swift()`: SE-0152 manifest selection follows the toolchain's
// tools version, not the language mode this manifest is compiled in.
//
// Floors: `swift-issue-reporting` 2.1.0 is the first tag of the split-out repo
// (its 1.x tags are pre-split history with the old module layout; a lower
// floor lets the resolver reach one that collides again). On the old identity
// 1.11.0 stays the floor: it ships the `OMIT_DYNAMIC_TEST_SUPPORT` env lever
// (pointfreeco/swift-issue-reporting#183) that demotes the
// `IssueReportingTestSupport` product from `.dynamic` to automatic linkage —
// what lets the WASM job link a test executable at all (see the `wasm` job in
// `.github/workflows/ci.yml`). swift-issue-reporting 2.1.0 carries the same
// lever.
#if compiler(>=6.4)
let issueReportingPackageName = "swift-issue-reporting"
let issueReportingPackage: Package.Dependency = .package(
    url: "https://github.com/pointfreeco/swift-issue-reporting",
    from: "2.1.0"
)
#else
let issueReportingPackageName = "xctest-dynamic-overlay"
let issueReportingPackage: Package.Dependency = .package(
    url: "https://github.com/pointfreeco/xctest-dynamic-overlay",
    from: "1.11.0"
)
#endif

#if swift(>=6.2)
let defaultIsolationTargets: [Target] = [
    .testTarget(
        name: "SwiftModelMainActorTests",
        dependencies: [
            "SwiftModel",
            .product(name: "Dependencies", package: "swift-dependencies"),
            // See SwiftModelTests for WASI exclusion rationale.
            .product(
                name: "IssueReportingTestSupport",
                package: issueReportingPackageName,
                condition: .when(platforms: [.macOS, .linux, .iOS, .tvOS, .watchOS, .macCatalyst, .android])
            ),
        ],
        swiftSettings: [
            .unsafeFlags(["-default-isolation", "MainActor"])
        ]
    )
]
#else
let defaultIsolationTargets: [Target] = []
#endif

// When `SWIFTPM_TARGET_WASI=1` is set in the environment, the manifest drops
// every test target except `SwiftModelTests`. This is the WASM CI's "run only
// the main test target" lever.
//
// Why it was introduced: WASI doesn't support dynamic libraries, and
// `IssueReportingTestSupport` is a `type:.dynamic` SwiftPM product. We
// platform-condition the dep out of all five test targets (search this file
// for `IssueReportingTestSupport`), but the test-executable link still tried
// to build `libIssueReportingTestSupport.wasm` regardless — SwiftPM
// materialises the product whenever ANY consumer in the resolved graph
// references it, even via a platform-failed condition. Physically removing the
// non-essential test targets was the surest way to keep it out of the link
// plan.
//
// That root cause is now fixed upstream: xctest-dynamic-overlay 1.11.0 added
// the `OMIT_DYNAMIC_TEST_SUPPORT` env lever
// (pointfreeco/swift-issue-reporting#183), which makes the product's linkage
// automatic instead of `.dynamic`, and the WASM CI job sets it.
//
// The lever is still required, though — for a second reason that only surfaced
// once the WASM job moved to `swift build --build-tests`. That builds the whole
// package rather than named targets, which pulls in the `SwiftModelBenchmarks`
// executable, and its harness doesn't compile for WASI (see the removal block
// at the bottom of this file).
//
// The Snapshot / Benchmark / MainActor / Macro tests don't add platform
// coverage that the main SwiftModelTests suite doesn't already provide for
// WASM. They stay enabled on every other platform.
let isWasiBuild = ProcessInfo.processInfo.environment["SWIFTPM_TARGET_WASI"] == "1"

let package = Package(
    name: "swift-model",
    platforms: [.macOS(.v11), .iOS(.v14), .tvOS(.v14), .watchOS(.v6), .macCatalyst(.v13)],
    products: [
        .library(
            name: "SwiftModel",
            targets: ["SwiftModel"]
        ),
    ],
    dependencies: [
        // Declared at file scope (search for `swiftDependenciesPackage`) so the
        // `#if swift(>=6.3)` gate around its `traits:` parameter sits outside
        // the array literal — PackageDescription rejects `#if` directives
        // between array elements.
        swiftDependenciesPackage,
        // swift-custom-dump 1.6.0 (2026-05-26) shipped the
        // `#if FoundationNetworking && canImport(FoundationNetworking)` guards
        // we previously carried on a fork (pointfreeco/swift-custom-dump#164).
        // The `canImport` arm keeps WASM (no `FoundationNetworking` module)
        // and Android (no module unless the bridge pulls it) compiling, and
        // `swift-snapshot-testing` already unions the `FoundationNetworking`
        // trait on across the shared `swift-custom-dump` identity — so a plain
        // version pin resolves cleanly. (History: the fork existed only because
        // upstream hadn't tagged the fix yet.)
        //
        // `traits: []` because SwiftModel does not use the two conformances that
        // trait gates (`NSURLRequest`, `URLRequest.NetworkServiceType`), and
        // SwiftPM enables a trait if ANY dependent in the resolved graph requests
        // it. Asking for custom-dump's DEFAULT traits (which include
        // `FoundationNetworking`) therefore forces it on for everyone who links
        // SwiftModel, and no `traits: []` on THEIR edge can undo it — this
        // non-test edge is sufficient on its own.
        //
        // For SwiftModel's own builds this is a no-op: `swift-snapshot-testing`
        // (test-only) unions the trait back on across the shared identity, so the
        // conformances stay available to our tests. It matters for consumers that
        // prune our test-only deps — an Android or WASM host linking SwiftModel
        // then really does drop the trait, which on Android keeps the ~16 MB
        // `libFoundationNetworking.so` out of the bridge's `DT_NEEDED`.
        // `swift-custom-dump` declares exactly one trait, so `[]` disables that
        // one and nothing else.
        .package(url: "https://github.com/pointfreeco/swift-custom-dump", from: "1.6.0", traits: []),
        // A RANGE, not `from:`. swift-syntax bumps its MAJOR version once per Swift
        // release (600 ≙ Swift 6.0, 601 ≙ 6.1, 602 ≙ 6.2, 603 ≙ 6.3), so the
        // `from: "600.0.0"` this used to carry meant `600.0.0..<601.0.0` — a hard
        // ceiling at Swift 6.0's swift-syntax. SwiftPM resolves package versions for
        // the whole graph regardless of platform conditions, so that ceiling was
        // inherited by every consumer and made SwiftModel unresolvable alongside any
        // package requiring a newer swift-syntax (e.g. swiftlang/swift-java, which
        // needs ≥ 603) — on *all* platforms, not just the one that pulled it in.
        //
        // The upper bound matches the two point-free packages already in this graph —
        // swift-macro-testing and swift-snapshot-testing both declare
        // `"509.0.0"..<"605.0.0"`. Deliberately NOT tightened to the highest major
        // verified here (603): a bound below theirs would make SwiftModel the binding
        // constraint on swift-syntax again the moment 604 ships, which is the exact
        // failure mode this change exists to remove.
        //
        // The lower bound is 604.0.0 (Swift 6.4's swift-syntax, since 1.6.1). `@Memoized`
        // is a body macro on a computed property or getter, and only 604's macro
        // expansion builds the implicit getter for it: with 603 every use fails with
        // "declaration is not a type with an optional code block". 1.6.0 still allowed
        // 600, so an app whose Package.resolved held 603.0.2 (parallel-apple) couldn't
        // use `@Memoized`. `swift-tools-version: 6.4` already requires a Swift 6.4
        // toolchain, whose swift-syntax is 604.
        //
        // Earlier, 600.0.1, 601.0.1, 602.0.0 and 603.0.2 were each verified to build the
        // macro plugin warning-free with byte-identical expansions; the workarounds below
        // date from that range and are harmless on 604.
        //
        // Two source-level constraints follow from supporting the whole range; both
        // are noted where they apply:
        //   • `Helpers.swift`'s `trailingIdentifier` exists because 603 makes
        //     `String.contains(_: String)` resolve to the macOS 13+ overload.
        //   • Both `MemberMacro` conformances implement the `conformingTo:` overload,
        //     which 603 deprecates the default forwarding for and 600 already offers.
        .package(url: "https://github.com/swiftlang/swift-syntax", "604.0.0"..<"605.0.0"),
        .package(url: "https://github.com/pointfreeco/swift-macro-testing", from: "0.6.0"),
        .package(url: "https://github.com/pointfreeco/swift-snapshot-testing", from: "1.18.6"),
        .package(url: "https://github.com/apple/swift-collections", from: "1.1.0"),
        .package(url: "https://github.com/pointfreeco/swift-identified-collections", from: "1.1.0"), // Used by SwiftModelBenchmarks only
        // IssueReporting / IssueReportingTestSupport — see `issueReportingPackage`
        // above: the package identity is a function of the toolchain.
        issueReportingPackage,
        .package(url: "https://github.com/pointfreeco/swift-clocks", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-async-algorithms", from: "1.0.0"),
        // `SwiftModel` imports ConcurrencyExtras directly (Internal/TestExpect.swift)
        // and previously reached it only transitively through swift-dependencies.
        // That compiles, but Xcode 27 builds each package product a dynamic
        // consumer depends on as its OWN dynamic framework and links a product
        // only against the products its target DECLARES — so the undeclared
        // import became "Undefined symbols: ConcurrencyExtras.AnyHashableSendable…"
        // at the SwiftModel framework link. Declare what is imported.
        .package(url: "https://github.com/pointfreeco/swift-concurrency-extras", from: "1.0.0"),
    ],
    targets: [
        .target(name: "SwiftModel", dependencies: [
            "SwiftModelMacros",
            .product(name: "Dependencies", package: "swift-dependencies"),
            .product(name: "CustomDump", package: "swift-custom-dump"),
            .product(name: "OrderedCollections", package: "swift-collections"),
            .product(name: "IssueReporting", package: issueReportingPackageName),
            .product(name: "ConcurrencyExtras", package: "swift-concurrency-extras"),
        ]),
        .testTarget(
            name: "SwiftModelTests",
            dependencies: [
                "SwiftModel",
                .product(name: "Dependencies", package: "swift-dependencies"),
                .product(name: "Clocks", package: "swift-clocks"),
                // `IssueReportingTestSupport` is a `type:.dynamic` product. WASI
                // (the WASM SDK target triple `wasm32-unknown-wasip1`) has no
                // shared-library / dlopen support, so SwiftPM refuses to link
                // dynamic products. List the platforms that DO support it
                // explicitly; WASI is excluded by omission. On WASI,
                // `reportIssue(...)` calls fall back to the runtime-warning
                // reporter; the `WASIBridgeIssueReporter` in `Utilities.swift`
                // re-registers as a swift-testing-bound reporter at process
                // startup so failures still surface as `Issue.record(...)`.
                //
                // With `OMIT_DYNAMIC_TEST_SUPPORT` set (see the WASM CI job)
                // the product links statically, so WASI could take the real
                // dependency and drop the bridge. Left as-is deliberately: the
                // suite doesn't run on WASI yet, so there's nothing to verify
                // that switch against.
                .product(
                    name: "IssueReportingTestSupport",
                    package: issueReportingPackageName,
                    condition: .when(platforms: [.macOS, .linux, .iOS, .tvOS, .watchOS, .macCatalyst, .android])
                ),
                .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
                .product(name: "IdentifiedCollections", package: "swift-identified-collections"),
            ],
            exclude: ["TESTING.md"]
        ),
        // Split off from `SwiftModelTests` so we can:
        //   • Skip these on regular CI runs by simply not naming the target (instead
        //     of `--skip Foo --skip Bar` per file).
        //   • Run the snapshot / benchmark suites in isolation when iterating on them.
        //   • Compile-check more of the test surface on platforms that can't host
        //     `InlineSnapshotTesting` (Apple-only types) — those constraints are now
        //     contained in `SwiftModelSnapshotTests` only.
        .testTarget(
            name: "SwiftModelBenchmarkTests",
            dependencies: [
                "SwiftModel",
                .product(name: "Dependencies", package: "swift-dependencies"),
                // See SwiftModelTests for WASI exclusion rationale.
                .product(
                    name: "IssueReportingTestSupport",
                    package: issueReportingPackageName,
                    condition: .when(platforms: [.macOS, .linux, .iOS, .tvOS, .watchOS, .macCatalyst, .android])
                ),
            ]
        ),
        .testTarget(
            name: "SwiftModelSnapshotTests",
            dependencies: [
                "SwiftModel",
                .product(name: "Dependencies", package: "swift-dependencies"),
                .product(name: "InlineSnapshotTesting", package: "swift-snapshot-testing", condition: .when(platforms: [.macOS, .linux])),
                .product(name: "Clocks", package: "swift-clocks"),
                // See SwiftModelTests for WASI exclusion rationale.
                .product(
                    name: "IssueReportingTestSupport",
                    package: issueReportingPackageName,
                    condition: .when(platforms: [.macOS, .linux, .iOS, .tvOS, .watchOS, .macCatalyst, .android])
                ),
            ]
        ),
        .macro(
            name: "SwiftModelMacros",
            dependencies: [
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax")
            ]
        ),
        .executableTarget(
            name: "SwiftModelBenchmarks",
            dependencies: [
                "SwiftModel",
                .product(name: "IdentifiedCollections", package: "swift-identified-collections"),
                // `Dependencies` is needed by Benchmarks.swift to declare a custom
                // `BenchDepKey: DependencyKey` for the trait-independent dep-override
                // benchmark — see the comment block at the top of Benchmarks.swift.
                .product(name: "Dependencies", package: "swift-dependencies"),
            ],
            path: "Sources/SwiftModelBenchmarks"
        ),
        .testTarget(
            name: "SwiftModelMacroTests",
            dependencies: [
                // SwiftModelMacros is a host-only macro target. Its test dependencies are
                // guarded here so that SwiftModelMacroTests can be compiled for cross-compilation
                // targets (like Android) as an empty stub. Source files use
                // #if canImport(SwiftModelMacros) to gate all real test code.
                .target(name: "SwiftModelMacros", condition: .when(platforms: [.macOS, .linux])),
                .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax", condition: .when(platforms: [.macOS, .linux])),
                .product(name: "Dependencies", package: "swift-dependencies"),
                .product(name: "MacroTesting", package: "swift-macro-testing", condition: .when(platforms: [.macOS, .linux])),
            ]
        ),
    ] + (isWasiBuild ? [] : defaultIsolationTargets),
    swiftLanguageModes: [.v6]
)

// On WASI we build only `SwiftModelTests` into the test executable; every
// other test target pulls in `IssueReportingTestSupport` (via direct dep,
// MacroTesting, or InlineSnapshotTesting) — a `type:.dynamic` SwiftPM product
// that WASI's linker rejects. Conditioning the individual product deps with
// `.when(platforms:)` doesn't keep it out of the test-executable link
// (something in the resolved graph still materialises it), so trimming the
// targets was the workaround.
//
// See the `isWasiBuild` comment above: `OMIT_DYNAMIC_TEST_SUPPORT` (upstream
// 1.11.0) now fixes that at the source, so the trimming is no longer what makes
// the link succeed — but it is still required, because `--build-tests` builds
// every target in the package and not all of them compile for WASI.
//
// Keep:
//   • `SwiftModel`        — the library under test
//   • `SwiftModelMacros`  — host-built macro plugin (`@Model` expansion)
//   • `SwiftModelTests`   — the test target we actually want to build
//
// `SwiftModelBenchmarks` is dropped too. It used to be kept here ("executable,
// unrelated to the test-link issue"), which held only while the WASM job built
// named targets — `swift build --build-tests` builds the whole package, and the
// benchmark harness doesn't compile for WASI: it's built on `DispatchTime` and
// `DispatchQueue.concurrentPerform`, neither of which exists there, and a
// wall-clock/multicore benchmark would be meaningless on single-threaded WASI
// regardless. It's a local executable, not a product, and nothing depends on it.
if isWasiBuild {
    package.targets.removeAll { target in
        target.name == "SwiftModelBenchmarkTests"
            || target.name == "SwiftModelSnapshotTests"
            || target.name == "SwiftModelMacroTests"
            || target.name == "SwiftModelBenchmarks"
    }
}
