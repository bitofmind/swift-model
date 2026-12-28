import Foundation
import Dependencies
import Observation
#if canImport(Dispatch)
import Dispatch
#endif

/// Returns whether the current execution context is the main thread.
/// On WASI (single-threaded), this is always true.
var isOnMainThread: Bool {
    #if os(WASI)
    return true
    #else
    return Thread.isMainThread
    #endif
}

/// Internal bridge so all framework code can access the model context directly
/// without going through the public `_context` access token.
extension Model {
    var modelContext: _ModelContext<Self> {
        get { _context._$modelContext }
        set { _updateContext(_ModelContextUpdate(newValue)) }
    }
}

extension Model {
    func assertInitialState(function: String = #function) {
        // Pre-anchor models (not live, no context, no snapshot) may be .destructed after a
        // previous test run (re-anchorable static dep models). Accept both .initial and .destructed.
        let src = modelContext._source
        let isPreAnchor = !src._isLive && src.reference.context == nil && !src.reference.isSnapshot
        let ok = isPreAnchor ? (lifetime == .initial || lifetime == .destructed) : (lifetime == .initial)
        if !ok {
            reportIssue("Calling \(function) on an anchored \(modelTypeName(Self.self)) model is not allowed and has no effect")
        }
    }

    func withSetupAccess(modify: (ModelSetupAccess<Self>) -> Void, function: String = #function) -> Self {
        assertInitialState(function: function)

        let access = modelSetup ?? ModelSetupAccess<Self>()
        modify(access)
        return withAccess(access)
    }

    var modelSetup: ModelSetupAccess<Self>? {
        // The stored reference, not `access`: a setup access is no observer (see its `access`).
        modelContext._access._reference as? ModelSetupAccess<Self>
    }
}

final class ModelSetupAccess<M: Model>: ModelAccess, @unchecked Sendable {
    var dependencies: [(inout ModelDependencies) -> Void] = []
    var setupClosures: [(M) -> Void] = []
    var activations: [(M) -> Void] = []

    var allDependencies: ((inout ModelDependencies) -> Void)? {
        if dependencies.isEmpty { return nil }
        return { [dependencies = dependencies] in
            for dependency in dependencies {
                dependency(&$0)
            }
        }
    }

    init() {
        super.init(useWeakReference: false)
    }

    /// Nil: it holds the model's setup and observes nothing. The handle a model was set up
    /// through keeps it after the model is added to a tree. If it counted as that handle's
    /// access, it would hide the `ModelAccess.current` and `fallbackTestAccess` that a handle
    /// without access falls back to, and a test would never see a write through it.
    override var access: ModelAccess? { nil }
}

extension Model {
    var typeDescription: String {
        String(describing: type(of: self))
    }

    func transaction<T>(_ callback: () throws -> T) rethrows -> T {
        try modelContext.transaction(callback)
    }
}

extension Model {
    var noAccess: Self {
        var copy = self
        copy.modelContext.access = nil
        return copy
    }

    var shallowCopy: Self {
        let src = modelContext._source
        if src._isLive { return self }  // internal direct-access copy — return as-is
        let ref = src.reference
        if ref.lifetime == .frozenCopy { return self }  // already a frozen snapshot
        if ref.context != nil {
            // Anchored: freeze the live state.
            // `makeFrozen` reads from `_stateHolder` without the lock (same as original behavior).
            var copy = self
            copy.modelContext.makeFrozen(id: ref.modelID)
            copy.modelContext.access = nil
            return copy
        }
        return self  // pre-anchor unlinked copy
    }
}

extension Model {
    func enforcedContext(_ function: StaticString = #function) -> Context<Self>? {
        enforcedContext("Calling \(function) on an unanchored \(modelTypeName(Self.self)) model is not allowed and has no effect\(unanchoredHint(wasEverAnchored: modelContext._source.reference.wasEverAnchored))")
    }

    func enforcedContext(_ message: @autoclosure () -> String) -> Context<Self>? {
        guard let context else {
            reportModelUseIssue(message(), .call)
            return nil
        }

        return context
    }
}

