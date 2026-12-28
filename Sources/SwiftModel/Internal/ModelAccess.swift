import Foundation

class ModelAccessReference: @unchecked Sendable {
    var access: ModelAccess? { fatalError() }
}

/// The observation/tracking hook for the SwiftModel framework.
///
/// Subclasses intercept property reads (`willAccess`) and writes (`didModify`) to implement
/// different observation strategies without coupling the model to any specific observer.
///
/// # Concrete subclasses
///
/// - `ModelSetupAccess<M>`: Pre-anchor only. Accumulates dependency overrides and
///   activation closures set via `.withActivation` / `.dependencies {}`. Extracted by
///   `Context.init` and then discarded — never stored on the context (would form a
///   retain cycle: context → access → anchor → context).
///
/// - Bare `ModelAccess(useWeakReference: false)`: Anchor holder. Created by `returningAnchor()`
///   when no other access is present. Its only role is holding `retainedObject = anchor`
///   so the anchor stays alive as long as the model value is held.
///
/// - `TestAccess<Root>`: Exhaustive test observer. Records every read and write for
///   assertion. `shouldPropagateToChildren = true`. Access is propagated via task-locals
///   (`ModelAccess.active` / `ModelAccess.current`): `ModelTester.model` wraps in
///   `usingActiveAccess`, predicate evaluation wraps in `usingActiveAccess`, and
///   `LocalValues`/`EnvironmentContext`/`PreferenceValues` capture `activeAccess` from the
///   model value and restore it via `usingActiveAccess` for their subscript calls.
///
/// - `ViewAccess` (pre-iOS 17 SwiftUI): Registers `context.onModify` callbacks per
///   accessed property and calls `objectWillChange.send()` on changes. Stored weakly
///   on context. `shouldPropagateToChildren = true`.
///
/// - `AccessCollector` (`Observed {}` streams, pre-iOS 17): Collects property accesses
///   during the closure, registers `onModify` callbacks, and re-runs on change. Installed
///   via `ModelAccess.$current` task-local — not on model values.
///   `shouldPropagateToChildren = false`.
///
/// # The three homes of access
///
/// 1. **Model value** (`_ModelContext._access: _ModelAccessBox`): Primary home. Carried
///    on the model struct. Read subscripts stamp access onto returned child model values
///    via `withAccessIfPropagateToChildren` — transiently at return time, NOT stored in
///    `_stateHolder.state`. Required so that test predicates and SwiftUI `body` closures
///    can read child model properties without an ambient task-local context.
///
/// 2. **Task-local propagation for metadata storage**: `Context.model` stamps
///    `ModelAccess.stampable` (`active` if it propagates, else `current`) onto the
///    returned model value.
///    `metadataModelContext()` (used by `willAccessStorage`/`didModifyStorage` etc.)
///    reads the same two values. Callers ensure the right access is active:
///    `ModelTester.model` and predicate evaluation use `usingActiveAccess(testAccess)`;
///    tasks created during `onActivate()` inherit `ModelAccess.current` via `usingAccess`.
///
/// 3. **Ambient** (`ModelAccess.current`, a task-local, and `ModelAccess.active`, a thread-local): Fallback when the
///    model value has no stored access. `usingAccess(_:)` wraps `onActivate()` so tasks
///    created inside inherit access for TestAccess task counting.
///
/// # shouldPropagateToChildren
///
/// When `true` (TestAccess, ViewAccess), the read subscripts in `_ModelSourceBox` call
/// `withAccessIfPropagateToChildren` on every child model value they return. This stamps
/// the access onto the child value's `_access` box so that subsequent property reads on
/// that value fire `willAccess` — even when no ambient access is active (e.g. in
/// SwiftUI `body` or test predicates).
///
/// The models inside `_stateHolder.state` never carry access; it is applied only to
/// the VALUE returned to the caller (transient, not persisted in stored state).
class ModelAccess: ModelAccessReference, @unchecked Sendable {
    /// Called before a tracked property is read / after it is written on a live context.
    ///
    /// `path` is an autoclosure: the tracked read/write path hands the key path over
    /// lazily, and only an override that keys its bookkeeping by key path (`TestAccess`,
    /// `ViewAccess`, the collectors) evaluates it. This class's own no-op implementations
    /// — which is what a bare anchor-holder access (`returningAnchor()` / `withAnchor()`
    /// with no observer) has — never form it. That matters: the `\_State.prop` literal
    /// is one process-wide object that `_swift_getKeyPath` retains on every evaluation,
    /// and it was the last shared cache line on the 8-thread read path once the observer
    /// tables were keyed by index. Overrides that need the key path more than once should
    /// bind it first (`let path = path()`).
    func willAccess<M: Model, Value>(from context: Context<M>, at path: @autoclosure () -> (KeyPath<M._ModelState, Value> & Sendable)) -> (() -> Void)? { nil }
    func didModify<M: Model, Value>(from context: Context<M>, at path: @autoclosure () -> (KeyPath<M._ModelState, Value> & Sendable)) -> (() -> Void)? { nil }

    /// A read of a tested tree's state through a handle that carries no access (a model kept
    /// from before it was added to the tree). Only the racy-read diagnostics look at it.
    func willAccessWithoutHandleAccess<M: Model, Value>(from context: Context<M>, at path: KeyPath<M._ModelState, Value>) {}

    /// A storage write that no access is notified of (no active access outside a predicate).
    /// Only the racy-read diagnostics look at it.
    func didModifyWithoutHandleAccess<M: Model, Value>(from context: Context<M>, at path: KeyPath<M._ModelState, Value>) {}

    /// A model task (`node.task`, `forEach`, …) of a tested tree was just created, on the
    /// creating thread. Only the racy-read diagnostics look at it.
    func modelTaskCreated() {}

    func didSend<M: Model, Event>(event: Event, from context: Context<M>) {}

    /// Acquired by `Context._modify` / `Context.stateTransaction` BEFORE acquiring the
    /// context lock, so that writers and readers use the same lock order
    /// (`access.lock` → `context.lock`). Without this, the writer's
    /// `release-context.lock → acquire-access.lock` sequence opened a race window where
    /// the reader (which already holds `access.lock` from inside its predicate
    /// evaluator) could acquire `context.lock`, read the updated `reference.state`, and
    /// run its assertion-clearing pass — all before the writer's post-lock callback got
    /// a chance to record the corresponding `valueUpdates` entry. The clearing pass
    /// would then see no entry to clear, and the entry would survive to the end-of-test
    /// exhaustion check.
    ///
    /// Default: no-op. `TestAccess` overrides to grab its `NSRecursiveLock`. Other
    /// access kinds (ViewAccess, AccessCollector) don't queue any state behind the
    /// reference write, so they don't need this serialization.
    func acquireWriteLock() {}
    func releaseWriteLock() {}

    /// The access whose write lock a writer must take BEFORE the context lock, or `nil` if
    /// this access owns no such lock and is *transparent* to that resolution.
    ///
    /// Default `nil`, matching the no-op `acquireWriteLock` above — and it has to be the
    /// default rather than an opt-out, because most `ModelAccess` subclasses are not
    /// writers at all but short-lived **probes** installed with `usingActiveAccess` to
    /// observe reads: `AccessCollector` (run by every `Observed`, `memoize` and
    /// `onChange`), `PathCollector`, the
    /// debug and undo collectors. A probe left standing as `ModelAccess.active` used to
    /// *terminate* the holder chain (`ModelAccess.active ?? … ?? ModelAccess.current`) at
    /// itself, so the writer took no write lock and then took the context lock — while a
    /// nested evaluation that ran with the probe cleared (`memoize`'s `observe` does
    /// exactly that, so nested memoizes don't inherit it) resolved the chain down to the
    /// real `TestAccess` and asked for the write lock with the context lock already held.
    /// That B→A against every other writer's A→B deadlocked a downstream test process
    /// (`MemoizeProbeLockInversionTests`). Resolving *through* probes keeps one order for
    /// everybody, and keeps the outer and nested resolutions on the same instance — which
    /// is what makes the recursive re-entry work (`NSRecursiveLock` re-enters on identity,
    /// not on "any `TestAccess`" — see `Context.transaction(writeLockHolder:_:)`).
    ///
    /// Stored rather than overridden: this is read on every write, and the branch is
    /// cheaper than a dynamic dispatch on the write path.
    @inline(__always)
    var writeLockOwner: ModelAccess? { ownsWriteLock ? self : nil }

    /// Called from the prelude of every `TaskCancellable`'s body — i.e. the
    /// FIRST time the task actually gets a CPU slot after being scheduled.
    /// Used by `TestAccess.settle()` to keep its quiet window open until
    /// every freshly-registered task has had a chance to execute at least
    /// once. Without this, settle would happily declare "quiet" while an
    /// `onActivate` task was still sitting in the cooperative pool waiting
    /// to be scheduled, then the task would later run and write a property
    /// AFTER settle's exhaustivity baseline had been reset.
    ///
    /// Default: no-op. `TestAccess` overrides to fire `_noteActivity`.
    func taskBodyStarted() {}

    /// The store that hosts signal-handler runs (`onSignal`, `onTeardown`). A run is
    /// never hosted by its own model, which may be removed while it runs — or already
    /// be gone, for the final `.removed` call. `nil` in production: runs are plain
    /// tasks. `TestAccess` returns a store it owns, so runs stay visible to `settle()`
    /// and the end-of-test task check after their model is gone.
    var signalWorkStore: Cancellations? { nil }

    /// While the test harness tears the model tree down at the end of a test, removal
    /// calls are deferred until after the exhaustion check (so they are neither checked
    /// nor reported). Returns `true` if `start` was deferred. Production: `false`.
    func deferRemovalCall(_ start: @escaping @Sendable () -> Void) -> Bool { false }

    /// A removed model keeps its last state until `release` resets it to its initial
    /// values (which breaks any retain cycle through its state). In production that is
    /// the last-seen TTL; under a test it is the end of the test scope, so tests read
    /// removed models the way production does, deterministically. Returns `true` if
    /// `release` was deferred; `false` to run it now. Production: `false`.
    func deferLastSeenRelease(_ release: @escaping @Sendable () -> Void) -> Bool { false }

    /// Records that a reactive body (`node.forEach` / `node.onChange`) delivered
    /// an element, keyed by its source location. Powers `settle()`'s runaway
    /// diagnostic: a registration that keeps firing right up to a settle timeout
    /// is almost certainly a non-`isSame` source or a feedback loop. Default:
    /// no-op (zero cost in production — `ModelAccess.current` is nil or a
    /// non-test access). `TestAccess` overrides to count.
    func reactiveBodyFired(_ fileAndLine: FileAndLine) {}

    /// Erased executor-drain hooks so the free `waitUntil` (which only has
    /// `ModelAccess.current`, not the generic `TestAccess<Root>`) can drive the
    /// model to a quiescence fixpoint. Defaults are inert; `TestAccess`
    /// overrides them when the per-test harness executor is active.
    var hasTestExecutorErased: Bool { false }
    func driveToStableFixpointErased() async -> Bool { true }

    var shouldPropagateToChildren: Bool { false }

    /// Returns the `ModelAccess` to install on a child model when propagating observation.
    ///
    /// The default implementation returns `self` when `shouldPropagateToChildren` is `true`,
    /// or `nil` to stop propagation. Subclasses can override this to return a different
    /// access instance (e.g. a depth-decremented wrapper) instead of `self`.
    func propagatingAccess() -> ModelAccess? { shouldPropagateToChildren ? self : nil }

    /// Whether the body of a `node.task` / `forEach` / `onChange` is running.
    @TaskLocal static var isInModelTask = false
    /// Whether model work is running, in a task of the model's or in a `node.transaction`.
    static var isInModelTaskContext: Bool { threadLocals.isInTransactionCallback || isInModelTask }
    /// The model whose `node.task` / `forEach` / `onChange` body is running (see
    /// `isRemovedModelWork`).
    @TaskLocal static var taskOwner: TaskOwner?
    @TaskLocal static var current: ModelAccess?
    /// The access that tracks the synchronous scope running on this thread (`usingActiveAccess`).
    ///
    /// Thread-local, not a `@TaskLocal`: before iOS 18 and macOS 15 the Swift runtime aborts when
    /// a task-local is bound in the body of `withTaskGroup`, and `memoize` and observed writes
    /// enter this scope. A task started in the scope doesn't inherit it: its reads run later.
    static var active: ModelAccess? { threadLocals.activeAccess }

    /// The access to stamp on a model value that a live context builds (`Context.model`,
    /// the activation copy): `active` if it propagates to children, else `current`.
    ///
    /// A non-propagating `active` access, such as the `AccessCollector` evaluating an
    /// `Observed`, `onChange` or `memoize` closure, only tracks that evaluation's reads.
    /// Stamped on a value it outlives the evaluation: a memoize that returns a model (an
    /// ancestor from `mapHierarchy`) caches the value, and a later write through it went to
    /// the collector instead of the model's observer, so a `TestAccess` never saw it. Reads
    /// during the evaluation still reach the collector, as `active` comes before the
    /// stamped access on the read path.
    static var stampable: ModelAccess? {
        if let active, active.shouldPropagateToChildren { return active }
        return current
    }

    override var access: ModelAccess? {
        self
    }

    final class Weak: ModelAccessReference, @unchecked Sendable {
        weak var _access: ModelAccess?

        init(_ access: ModelAccess? = nil) {
            self._access = access
        }

        override var access: ModelAccess? {
            _access
        }
    }

    private var _weak: Weak?

    /// Retains an associated object (e.g. a ModelAnchor) for the lifetime of this access object.
    /// Used by `withAnchor()` as a cross-platform alternative to `objc_setAssociatedObject`.
    var retainedObject: AnyObject?

    var reference: ModelAccessReference {
        _weak ?? self
    }

    typealias Reference = ModelAccessReference

    /// See `writeLockOwner`. Only `TestAccess` passes `true`.
    let ownsWriteLock: Bool

    init(useWeakReference: Bool, ownsWriteLock: Bool = false) {
        self.ownsWriteLock = ownsWriteLock
        if useWeakReference {
            let weak = Weak()
            _weak = weak
            super.init()
            weak._access = self
        } else {
            super.init()
        }
    }
}

extension Model {
    var access: ModelAccess? {
        modelContext.access
    }

    func withAccess(_ access: ModelAccess?) -> Self {
        var model = self
        model.modelContext.access = access
        return model
    }

    func withAccessIfPropagateToChildren(_ access: ModelAccess?) -> Self {
        var model = self
        if let childAccess = access?.propagatingAccess() {
            model.modelContext.access = childAccess
        }
        return model
    }
}

func usingAccess<T>(_ access: ModelAccess?, operation: () throws -> T) rethrows -> T {
    try ModelAccess.$current.withValue(access, operation: operation)
}

func usingActiveAccess<T>(_ access: ModelAccess?, operation: () throws -> T) rethrows -> T {
    let threadLocals = threadLocals
    let previous = threadLocals.activeAccess
    threadLocals.activeAccess = access
    defer { threadLocals.activeAccess = previous }
    return try operation()
}

/// Which model a piece of work belongs to, held weakly so that work running past its
/// model's removal neither keeps the context alive nor loses track of whose it was.
final class TaskOwner: @unchecked Sendable {
    weak var context: AnyContext?
    /// Where the owning work was started (a `node.task` / `forEach` body), for diagnostics
    /// such as a removed-model write. The strings already exist on the task, so keeping them
    /// costs nothing; they are only formatted when an issue is reported.
    let modelName: String?
    let taskName: String?
    let fileAndLine: FileAndLine?

    init(_ context: AnyContext, modelName: String? = nil, taskName: String? = nil, fileAndLine: FileAndLine? = nil) {
        self.context = context
        self.modelName = modelName
        self.taskName = taskName
        self.fileAndLine = fileAndLine
    }

    /// "task "name" of Model, started at File.swift:12", or nil when the work has no site.
    var siteDescription: String? {
        guard let taskName else { return nil }
        var text = "task \"\(taskName)\""
        if let modelName { text += " of \(modelName)" }
        if let fileAndLine, !taskName.contains(fileAndLine.description) { text += ", started at \(fileAndLine.description)" }
        return text
    }
}

extension ModelAccess {
    /// True while the running work belongs to a model that is being (or was) torn down:
    /// its tasks unwinding after removal cancelled them (`defer { isLoading = false }`),
    /// its `onCancel` running during teardown, or its signal handlers' runs (`onTeardown`,
    /// the `.removed` call, a run still unwinding). Such work writing the removed models
    /// is expected cleanup, so those writes are dropped without a report. So is a
    /// `node.ifAlive` body whose model was removed while it ran (see `AliveScope`).
    static var isRemovedModelWork: Bool {
        if AliveScope.current?.coversRemovedModelWork == true { return true }
        guard let owner = threadLocals.cancellingOwner ?? taskOwner else { return false }
        guard let context = owner.context else { return true }
        return context.isDestructed
    }
}
