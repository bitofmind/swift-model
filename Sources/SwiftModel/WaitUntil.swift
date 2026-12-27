/// Waits until `condition` is true. Returns at once if it already is.
///
/// ```swift
/// try await waitUntil { catalog != nil || loadFailed }
/// ```
///
/// `condition` can read any number of anchored models, and is evaluated again whenever
/// something it read changes. Every change is seen, so a condition that is true only briefly
/// still ends the wait. It may therefore be false again when the caller continues: use
/// ``waitFor(_:)`` to get the value that ended the wait. The exception is a memoized property:
/// it can skip a value that was replaced at once, so read the stored properties to catch those.
///
/// The wait has no timeout: cancel the task to stop it. A `node.task` is cancelled with its model.
/// A wait in another task goes on after a model it reads is removed; to end it then, include
/// `!node.isAlive` in the condition.
///
/// - Parameter condition: The condition to wait for. Runs on the thread that made the change, so keep it fast.
/// - Throws: `CancellationError` if the task is cancelled, also when it was cancelled before the call.
public func waitUntil(_ condition: @escaping @Sendable () -> Bool) async throws {
    try await waitFor { condition() ? () : nil }
}

/// Waits until `value` returns something other than `nil`, and returns it.
/// Returns at once if it already does.
///
/// ```swift
/// let url = try await waitFor { documentURL }
/// ```
///
/// See ``waitUntil(_:)`` for how changes, cancellation and removed models are handled.
///
/// - Parameter value: The value to wait for. Runs on the thread that made the change, so keep it fast.
/// - Returns: The first value that wasn't `nil`.
/// - Throws: `CancellationError` if the task is cancelled, also when it was cancelled before the call.
@discardableResult
public func waitFor<T: Sendable>(_ value: @escaping @Sendable () -> T?) async throws -> T {
    try Task.checkCancellation()
    for await value in Observed(access: value, isSame: nil, coalesceUpdates: false) {
        guard let value else { continue }
        // The change that ended the wait can still be delivered after a cancellation.
        try Task.checkCancellation()
        return value
    }
    // The stream only ends when the task is cancelled.
    throw CancellationError()
}

// `waitFor { isReady }` compiles without these, as a `Bool?` that is never nil, and returns
// `false` at once. They are deprecated rather than unavailable because the compiler skips an
// unavailable overload and picks the one above. The `Bool` one also catches a closure with
// several statements, which the generic one doesn't.

@_documentation(visibility: internal)
@available(*, deprecated, message: "The value is never nil, so this returns at once. Use waitUntil to wait for a condition.")
@discardableResult
public func waitFor(_ value: @escaping @Sendable () -> Bool) async throws -> Bool {
    try Task.checkCancellation()
    return value()
}

@_documentation(visibility: internal)
@available(*, deprecated, message: "The value is never nil, so this returns at once. Use waitUntil to wait for a condition.")
@discardableResult
public func waitFor<T: Sendable>(_ value: @escaping @Sendable () -> T) async throws -> T {
    try Task.checkCancellation()
    return value()
}
