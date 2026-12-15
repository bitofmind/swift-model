import Foundation

/// A handle to an activity or action that supports cancellation.
///
/// `node.task`, `forEach`, `onChange` and the other helpers that start work return one.
/// It was named `Cancellable` before 1.11, which clashed with Combine's `Cancellable`
/// in files that import both.
public protocol ModelCancellable: Sendable {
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

public extension ModelCancellable {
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

/// The name `ModelCancellable` had before 1.11.
@available(*, deprecated, renamed: "ModelCancellable", message: "Renamed to avoid the clash with Combine's Cancellable. The old name is removed in 2.0.")
public typealias Cancellable = ModelCancellable
