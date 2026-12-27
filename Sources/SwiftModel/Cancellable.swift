import Foundation

/// A handle to an activity or action that supports cancellation.
///
/// `node.task`, `forEach`, `onChange` and the other helpers that start work return one.
public protocol ModelCancellable: Sendable {
    /// Cancel the activity.
    func cancel()

    /// Cancel the activity of a model when `model.cancelAll(for: key)` is called for the provided `key`.
    /// If `cancelPrevious` is true, any previous activity set up to be cancelled for `key`
    /// is first cancelled.
    ///
    ///     model.task { ... }.cancel(for: myKey, cancelPrevious: true)
    @discardableResult
    func cancel(for key: some Hashable&Sendable, cancelPrevious: Bool) -> Self
}

public extension ModelCancellable {
    /// Cancel the activity of a model when `model.cancelAll(for: key)` is called for the provided `key`
    ///
    ///     model.task { ... }.cancel(for: myKey)
    @inlinable @discardableResult
    func cancel(for key: some Hashable&Sendable) -> Self {
        cancel(for: key, cancelPrevious: false)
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
