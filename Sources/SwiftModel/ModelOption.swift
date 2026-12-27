import Foundation

/// Options that change how an anchored model hierarchy behaves.
///
/// Pass them when anchoring a model, with `withAnchor(options:)` or
/// `returningAnchor(options:)`. Every model in the hierarchy uses the options of the root
/// it is anchored under.
///
/// The raw value is not part of the API: build options only from the static members.
public struct ModelOption: OptionSet, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    /// Every model has a single owner since 2.0, so there is nothing to turn on.
    @available(*, deprecated, message: "Every model has a single owner since 2.0. Remove the option.")
    public static let singleOwnership: ModelOption = []

    @TaskLocal static var current: ModelOption = []

    /// Disable ObservationRegistrar and use AccessCollector for dependency tracking.
    ///
    /// When enabled, uses the custom AccessCollector implementation for tracking
    /// property accesses instead of Swift's built-in ObservationRegistrar (macOS 14+).
    ///
    /// This allows testing both observation mechanisms side-by-side.
    internal static let disableObservationRegistrar = ModelOption(rawValue: 1 << 0)
    
    /// Disable update coalescing for memoized properties.
    ///
    /// By default, memoize batches multiple rapid dependency changes into a single
    /// recomputation for better performance. When this option is enabled, memoize will
    /// instead recompute synchronously on every dependency change.
    ///
    /// This is useful for testing when you need predictable, synchronous behavior,
    /// or for debugging to see every intermediate state.
    internal static let disableMemoizeCoalescing = ModelOption(rawValue: 1 << 1)

    /// Enable lazy child context creation for collection elements.
    ///
    /// When enabled, child models inside collections (e.g. `var posts: [Post]`) are not
    /// immediately given a `Context` during `withAnchor()`. Instead, each child's context
    /// is created on demand — triggered by the first write, `node` use, or any other
    /// operation that requires a live context.
    ///
    /// This benefits large arrays shown in lazy scroll views where only a small fraction
    /// of items are ever rendered. For a list of 2000 posts showing 20 visible items,
    /// only 20 child contexts are created instead of 2000 (~54% faster anchor time).
    ///
    /// Direct single-model children (e.g. `var child: Child`) are always created eagerly
    /// regardless of this option, so hierarchy APIs, dependency inheritance, and
    /// `onActivate()` are unaffected for non-collection children.
    internal static let lazyChildContexts = ModelOption(rawValue: 1 << 2)

    /// Disable main-thread observation bridging.
    ///
    /// SwiftModel maintains a second `ObservationRegistrar` whose `willSet`/`didSet`
    /// notifications fire on the main thread, separate from the regular background
    /// registrar that fires on the mutating thread. This main-thread channel exists so
    /// that UI frameworks that consume `Observable` from the main thread — SwiftUI,
    /// UIKit, AppKit — receive their tracker callbacks safely, even when the model is
    /// mutated from a background task.
    ///
    /// The main channel uses `Task { @MainActor in ... }` to deliver notifications.
    /// Default behavior:
    ///   - **Apple platforms** (`canImport(Darwin)`): enabled. `@MainActor` runs on the
    ///     RunLoop-driven main thread, so notifications are delivered reliably.
    ///   - **Non-Apple platforms** (Linux, Android, WASM): disabled automatically — no
    ///     SwiftUI/UIKit/AppKit consumer exists, and on Android the platform's UI thread
    ///     runs Android's `Looper`, not libdispatch's main queue, so `@MainActor` work
    ///     never executes and main-channel notifications would be lost.
    ///
    /// Set this option on Apple platforms to skip the main-channel work when you know
    /// SwiftUI/UIKit/AppKit isn't observing the model graph — server-side macOS, CLI
    /// tools, AppKit apps using KVO instead of `@dynamicMemberLookup`, etc. Skipping
    /// saves one observation fire per mutation plus the cooperative-pool hop into
    /// `@MainActor`.
    internal static let disableMainThreadObservation = ModelOption(rawValue: 1 << 3)

#if DEBUG
    /// Call `_memoizeReevaluationWillCheckTeardown` from this tree's background memoize
    /// re-evaluations (tests only, see `MemoizeHazardTests`). Other trees never look at it.
    internal static let memoizeReevaluationHook = ModelOption(rawValue: 1 << 6)
#endif
}
