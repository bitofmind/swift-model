@preconcurrency import Foundation
import Dependencies
import ConcurrencyExtras

// MARK: - UndoAvailability

/// The combined undo/redo availability state emitted by an ``UndoBackend``.
public struct UndoAvailability: Sendable, Equatable {
    public var canUndo: Bool
    public var canRedo: Bool

    public init(canUndo: Bool = false, canRedo: Bool = false) {
        self.canUndo = canUndo
        self.canRedo = canRedo
    }
}

// MARK: - ModelUndoEntry

/// A single undoable action produced by ``ModelNode/trackUndo(_:)``/``ModelNode/trackUndo()``.
///
/// An entry encapsulates both how to *apply* a state restoration and how to
/// *capture* the reverse action (for redo when undoing, or undo when redoing).
/// ``UndoBackend`` implementations store and replay entries without needing
/// any knowledge of SwiftModel internals.
public struct ModelUndoEntry: Sendable {
    /// Restores the model to the state this entry represents.
    public let apply: @Sendable () -> Void

    /// Returns an entry representing the *current* live model state.
    ///
    /// Call this **before** ``apply`` to capture a reverse action. The returned
    /// entry's ``apply`` will restore the state that existed before this entry
    /// was applied.
    public let captureReverse: @Sendable () -> ModelUndoEntry
}

// MARK: - UndoBackend protocol

/// A backend that stores and replays ``ModelUndoEntry`` values for undo/redo.
///
/// Implement this protocol to provide a custom undo system. Two implementations
/// are included:
/// - ``ModelUndoStack``: An in-memory stack you drive directly.
/// - ``UndoManagerBackend``: Bridges to a Foundation `UndoManager`.
///
/// Set the backend on the ``ModelUndoSystem`` dependency, when anchoring or later
/// (see ``ModelUndoSystem/backend``):
///
/// ```swift
/// let stack = ModelUndoStack()
/// let model = MyModel().withAnchor {
///     $0.undoSystem.backend = stack
/// }
/// ```
public protocol UndoBackend: Sendable {
    /// A stream that yields the current availability immediately and on every change.
    var availability: AsyncStream<UndoAvailability> { get }

    /// Called when a tracked property changes. Store the entry for later replay.
    func push(_ entry: ModelUndoEntry)

    /// Pop the most recent undo entry and apply it, pushing its reverse onto the redo stack.
    func undo()

    /// Pop the most recent redo entry and apply it, pushing its reverse onto the undo stack.
    func redo()
}

// MARK: - _SyncAvailabilityObservable

/// Internal protocol adopted by ``ModelUndoStack`` to deliver availability updates
/// synchronously — without going through the Swift cooperative thread pool.
///
/// ``ModelUndoSystem/onActivate()`` checks for this conformance and, when present,
/// registers a sync observer instead of using `node.forEach(backend.availability)`.
/// This avoids async scheduling latency and ensures `canUndo`/`canRedo` are always
/// current immediately after `undo()`/`redo()` returns.
private protocol _SyncAvailabilityObservable: Sendable {
    /// Registers `callback` to be called synchronously (on the calling thread) whenever
    /// undo availability changes. `callback` is also called once immediately with the
    /// current state before `_addSyncObserver` returns.
    ///
    /// Returns a cancel closure. Call it to unregister the observer.
    func _addSyncObserver(_ callback: @escaping @Sendable (UndoAvailability) -> Void) -> @Sendable () -> Void
}

// MARK: - ModelUndoStack

/// An in-memory ``UndoBackend`` with a simple push/undo/redo stack.
///
/// ```swift
/// let stack = ModelUndoStack()
/// let model = MyModel().withAnchor {
///     $0.undoSystem.backend = stack
/// }
///
/// stack.undo()
/// stack.redo()
/// print(stack.canUndo, stack.canRedo)
/// ```
public final class ModelUndoStack: UndoBackend, @unchecked Sendable {
    private let lock = NSLock()
    /// Serializes whole undo/redo operations (pop → captureReverse → apply → push-back).
    /// Distinct from `lock`, which only guards the collections: `apply()` runs model
    /// restores that take the hierarchy lock, and writers holding the hierarchy lock
    /// call `push` — holding `lock` across `apply()` would create an AB-BA with them,
    /// while `operationLock` is never taken on the writer/push path. Recursive so sync
    /// availability observers may call `undo()`/`redo()` re-entrantly.
    private let operationLock = NSRecursiveLock()
    private var undoEntries: [ModelUndoEntry] = []
    private var redoEntries: [ModelUndoEntry] = []
    private var continuations: [Int: AsyncStream<UndoAvailability>.Continuation] = [:]
    private var syncObservers: [Int: @Sendable (UndoAvailability) -> Void] = [:]
    private var nextKey = 0

    public init() {}

    /// The current undo availability (synchronous read for tests and direct use).
    public var canUndo: Bool { lock { !undoEntries.isEmpty } }
    /// The current redo availability (synchronous read for tests and direct use).
    public var canRedo: Bool { lock { !redoEntries.isEmpty } }

    public var availability: AsyncStream<UndoAvailability> {
        let key = lock { defer { nextKey += 1 }; return nextKey }
        return AsyncStream { [weak self] cont in
            guard let self else { cont.finish(); return }
            self.lock { self.continuations[key] = cont }
            cont.yield(UndoAvailability(canUndo: self.canUndo, canRedo: self.canRedo))
            cont.onTermination = { [weak self] _ in
                self?.lock { _ = self?.continuations.removeValue(forKey: key) }
            }
        }.removeDuplicates().eraseToStream()
    }

    public func push(_ entry: ModelUndoEntry) {
        let (wasEmpty, hadRedo) = lock {
            let was = undoEntries.isEmpty
            let had = !redoEntries.isEmpty
            undoEntries.append(entry)
            redoEntries.removeAll()
            return (was, had)
        }
        if wasEmpty || hadRedo { notifyAll() }
    }

    public func undo() {
        // Serialize the whole operation: two concurrent `undo()` calls could
        // otherwise pop entries N and N-1 and interleave their
        // captureReverse/apply, each snapshotting state mid-restore of the
        // other → corrupted redo entries.
        operationLock {
            guard let entry = lock({ undoEntries.popLast() }) else { return }
            let reverse = entry.captureReverse()
            entry.apply()
            lock { redoEntries.append(reverse) }
            notifyAll()
        }
    }

    public func redo() {
        // Same serialization as `undo()`.
        operationLock {
            guard let entry = lock({ redoEntries.popLast() }) else { return }
            let reverse = entry.captureReverse()
            entry.apply()
            lock { undoEntries.append(reverse) }
            notifyAll()
        }
    }

    private func notifyAll() {
        // Snapshot both flags in ONE lock acquisition — separate `canUndo` /
        // `canRedo` reads can report a combination that never existed.
        let avail = lock { UndoAvailability(canUndo: !undoEntries.isEmpty, canRedo: !redoEntries.isEmpty) }
        // Call sync observers first — they update canUndo/canRedo on the model immediately,
        // without any cooperative-pool scheduling. Copy the dict outside the lock so that
        // observers are free to call undo()/redo()/push() without deadlocking.
        let syncs = lock { syncObservers }
        for observer in syncs.values { observer(avail) }
        let conts = lock { continuations }
        for cont in conts.values { cont.yield(avail) }
    }
}

extension ModelUndoStack: _SyncAvailabilityObservable {
    fileprivate func _addSyncObserver(_ callback: @escaping @Sendable (UndoAvailability) -> Void) -> @Sendable () -> Void {
        // Register the observer and capture the current availability atomically under the lock,
        // then deliver the initial state synchronously outside the lock.
        let (key, initialAvail): (Int, UndoAvailability) = lock {
            let k = nextKey
            nextKey += 1
            syncObservers[k] = callback
            return (k, UndoAvailability(canUndo: !undoEntries.isEmpty, canRedo: !redoEntries.isEmpty))
        }
        callback(initialAvail)
        return { [weak self] in
            self?.lock { _ = self?.syncObservers.removeValue(forKey: key) }
        }
    }
}

// MARK: - ModelUndoSystem (@Model dependency)

/// The undo/redo dependency injected into the model hierarchy.
///
/// Set a ``backend`` to enable undo/redo, either when anchoring or later on the live
/// model. ``canUndo`` and ``canRedo`` are observable model properties that follow the
/// current backend's stack.
///
/// ```swift
/// let stack = ModelUndoStack()
/// let model = MyModel().withAnchor {
///     $0.undoSystem.backend = stack
/// }
/// ```
///
/// In your model, call ``ModelNode/trackUndo(_:)`` from `onActivate` to
/// register which properties participate in undo:
///
/// ```swift
/// func onActivate() {
///     node.trackUndo(\.title, \.items)
/// }
/// ```
///
/// Access from views via `model.node.undoSystem`:
///
/// ```swift
/// Button("Undo") { model.node.undoSystem.undo() }
///     .disabled(!model.node.undoSystem.canUndo)
/// ```
@Model public struct ModelUndoSystem {
    /// The backend that stores undo/redo entries.
    ///
    /// Set it when anchoring (`withAnchor { $0.undoSystem.backend = stack }`) or later on
    /// the live model (`model.node.undoSystem.backend = stack`), for example once a view
    /// has an `UndoManager`. Undo history starts when a backend is set: changes made while
    /// there is none are not recorded. Replacing the backend sends later changes to the
    /// new one, and ``canUndo`` and ``canRedo`` follow it. Setting `nil` stops recording.
    public var backend: (any UndoBackend)? = nil

    // The stored availability. `canUndo` and `canRedo` are the public read side; only the
    // backend's availability updates should write them.
    var undoAvailable = false
    var redoAvailable = false

    /// Whether there is at least one undoable action available.
    public var canUndo: Bool {
        get { undoAvailable }
        @available(*, deprecated, message: "canUndo follows the backend; set the backend instead of writing it.")
        nonmutating set { undoAvailable = newValue }
    }

    /// Whether there is at least one redoable action available.
    public var canRedo: Bool {
        get { redoAvailable }
        @available(*, deprecated, message: "canRedo follows the backend; set the backend instead of writing it.")
        nonmutating set { redoAvailable = newValue }
    }

    public init() {}

    /// Undo the most recent tracked change.
    public func undo() { backend?.undo() }
    /// Redo the most recently undone change.
    public func redo() { backend?.redo() }

    public func onActivate() {
        // The current backend's availability observer. Replaced whenever the backend is.
        let observer = LockIsolated<(@Sendable () -> Void)?>(nil)

        @Sendable func observe(_ backend: (any UndoBackend)?) {
            observer.withValue { cancel in
                cancel?()
                cancel = nil
            }
            guard let backend else {
                undoAvailable = false
                redoAvailable = false
                return
            }
            let cancel: @Sendable () -> Void
            if let syncBackend = backend as? any _SyncAvailabilityObservable {
                // Fast path: update the availability synchronously on the calling thread,
                // so it is current as soon as undo()/redo() returns.
                cancel = syncBackend._addSyncObserver { [self] avail in
                    undoAvailable = avail.canUndo
                    redoAvailable = avail.canRedo
                }
            } else {
                // Custom UndoBackend implementations that don't conform to
                // _SyncAvailabilityObservable use the async stream.
                let task = node.forEach(backend.availability) { [self] avail in
                    undoAvailable = avail.canUndo
                    redoAvailable = avail.canRedo
                }
                cancel = { task.cancel() }
            }
            observer.withValue { $0 = cancel }
        }

        observe(backend)
        let stopWatching = _onBackendChange(observe)
        node.onCancel {
            stopWatching()
            observer.withValue { cancel in
                cancel?()
                cancel = nil
            }
        }
    }

    /// Calls `body` with the new backend after each write to ``backend``, synchronously
    /// once the write's lock is released. Returns a closure that stops it.
    func _onBackendChange(_ body: @escaping @Sendable ((any UndoBackend)?) -> Void) -> @Sendable () -> Void {
        guard let context = node._context else { return {} }
        return context.onModify(for: \_State.backend) { finished, _ in
            guard !finished else { return nil }
            return { body(withUntrackedModelReads { self.backend }) }
        }
    }
}

extension ModelUndoSystem: DependencyKey {
    public static var liveValue: ModelUndoSystem { ModelUndoSystem() }
    public static var testValue: ModelUndoSystem { ModelUndoSystem() }
}

extension DependencyValues {
    /// The undo system used by ``ModelNode/trackUndo(_:)`` to record undoable changes.
    public var undoSystem: ModelUndoSystem {
        get { self[ModelUndoSystem.self] }
        set { self[ModelUndoSystem.self] = newValue }
    }
}
