/// The framework systems a `@Model` property or a storage key can be excluded from.
///
/// Use it with ``ModelExcluded(_:)`` on a stored property, or with the `excluded:` parameter of
/// a ``LocalStorage``, ``EnvironmentStorage`` or ``PreferenceStorage`` key:
///
/// ```swift
/// @Model struct Player {
///     var position = 0
///     @ModelExcluded var scenarioLog: [String] = []                  // every system
///     @ModelExcluded(.exhaustivity) var generation = 0               // tests only
///     @ModelExcluded(.undo, .modifications) var scrollOffset = 0.0   // these two
/// }
/// ```
public struct ModelExclusion: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Exhaustivity never asks a test to assert writes to it. Tracking, observation,
    /// `expect { }` and the rest of the model are unchanged.
    public static let exhaustivity = ModelExclusion(rawValue: 1 << 0)

    /// `trackUndo()` does not record it, so changing it neither pushes an undo entry nor is
    /// reverted by undo.
    public static let undo = ModelExclusion(rawValue: 1 << 1)

    /// `observeModifications()` does not fire for it.
    public static let modifications = ModelExclusion(rawValue: 1 << 2)

    /// Every system, including ones added in later releases. This is what a bare
    /// `@ModelExcluded` means.
    public static let all = ModelExclusion(rawValue: .max)
}
