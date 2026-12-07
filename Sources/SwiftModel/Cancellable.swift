import Foundation

/// A protocol indicating that an activity or action supports cancellation.
public protocol Cancellable: Sendable {
    /// Cancel the activity.
    func cancel()

    /// The conformer's implementation of keyed cancellation.
    ///
    /// This is the protocol's single requirement for keyed cancellation. It keeps its original name so
    /// existing conformers keep compiling. Callers should use ``cancel(for:cancelPrevious:)``, the preferred
    /// spelling, which forwards here. (The requirement can't carry a deprecation attribute, since the
    /// forwarding default would then warn.)
    @discardableResult
    func cancel(for key: some Hashable&Sendable, cancelInFlight: Bool) -> Self
}

public extension Cancellable {
    /// Cancel the activity of a model when  when `model.cancelAll(for: key)` is called for the  provided `key`
    ///
    ///     model.task { ... }.cancel(for: myKey)
    @inlinable @discardableResult
    func cancel(for key: some Hashable&Sendable) -> Self {
        cancel(for: key, cancelPrevious: false)
    }

    /// Cancel the activity of a model when `model.cancelAll(for: key)` is called for the provided `key`.
    /// If `cancelPrevious` is true, any previous activity set up to be cancelled for `key`
    /// is first cancelled.
    ///
    ///     model.task { ... }.cancel(for: myKey, cancelPrevious: true)
    @discardableResult
    func cancel(for key: some Hashable&Sendable, cancelPrevious: Bool) -> Self {
        cancel(for: key, cancelInFlight: cancelPrevious)
    }

    /// Cancels any previously active task (using a key based of source location).
    ///
    ///     func onReload() {
    ///         task { ... }.cancelPrevious()
    ///     }
    @discardableResult
    func cancelPrevious(fileID: StaticString = #fileID, filePath: StaticString = #filePath, line: UInt = #line, column: UInt = #column) -> Self {
        cancel(for: FileAndLine(fileID: fileID, filePath: filePath, line: line, column: column), cancelPrevious: true)
    }

    /// Deprecated spelling of ``cancelPrevious(fileID:filePath:line:column:)``.
    @available(*, deprecated, renamed: "cancelPrevious(fileID:filePath:line:column:)")
    @discardableResult
    func cancelInFlight(fileID: StaticString = #fileID, filePath: StaticString = #filePath, line: UInt = #line, column: UInt = #column) -> Self {
        cancelPrevious(fileID: fileID, filePath: filePath, line: line, column: column)
    }

    /// Let this cancellable inherit the the context of any containing context
    ///
    ///     func onReload() {
    ///         task {
    ///             forEach(...) { ... }
    ///                 .inheritCancellationContext() // Will be cancelled if containing task is cancelled.
    ///         }.cancelPrevious()
    ///     }
    @discardableResult
    func inheritCancellationContext() -> Self {
        for cancellableKey in AnyCancellable.inheritedContexts {
            cancel(for: cancellableKey, cancelPrevious: false)
        }
        return self
    }
}
