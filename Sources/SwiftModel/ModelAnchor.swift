import Foundation
import Dependencies

public extension Model {
    /// Anchors and activates the model, retaining the anchor for the lifetime of the model.
    ///
    /// Once a model is anchored, it and any its descendant models will be activated,
    /// and the model's `onActivate()` will be called.
    /// Any new models added to the hierarchy will be activated, and any models removed
    /// will be deactivated.
    ///
    ///     AppView(model: AppModel().withAnchor())
    ///
    /// Or if you need to override some dependencies:
    ///
    ///     AppView(model: AppModel().withAnchor {
    ///        $0.uuid = .incrementing
    ///        $0.locale = Locale(identifier: "en_US")
    ///     })
    ///
    /// When called inside a `@Test(.modelTesting)` function, `withAnchor()` automatically
    /// connects the model to the test scope — no `ModelTester` reference is needed.
    /// A scope tracks a single anchored root, so a second model has to be a child of that
    /// root or be anchored inside a nested `withModelTesting { }` scope of its own; a second
    /// `withAnchor()` in the same scope reports an issue naming both models.
    ///
    /// - Parameters:
    ///   - options: Options for the anchored hierarchy, such as `.singleOwnership`.
    ///   - dependencies: A closure for overriding dependencies that will be accessed by the model.
    func withAnchor(
        options: ModelOption = [],
        withDependencies dependencies: @escaping (inout ModelDependencies) -> Void = { _ in },
        fileID: StaticString = #fileID,
        filePath: StaticString = #filePath,
        line: UInt = #line,
        column: UInt = #column
    ) -> Self {
        if !options.isEmpty {
            return ModelOption.$current.withValue(ModelOption.current.union(options)) {
                withAnchor(withDependencies: dependencies, fileID: fileID, filePath: filePath, line: line, column: column)
            }
        }
        // When called inside a @Test(.modelTesting) test, auto-connect to the test scope.
        if let slot = _ModelTestingLocals.scope as? _PendingModelTestScope {
            assertInitialState(function: "withAnchor()")
            let fileAndLine = FileAndLine(fileID: fileID, filePath: filePath, line: line, column: column)
            let slotDependencies = slot.dependencies
            let mergedDependencies: (inout ModelDependencies) -> Void = { deps in
                slotDependencies(&deps)
                dependencies(&deps)
            }
            let tester = ModelTester(
                self,
                exhaustivity: slot.initialExhaustivity,
                dependencies: mergedDependencies,
                exclusionLayers: slot.exclusionLayers,
                diagnostics: slot.diagnostics,
                fileID: fileID,
                filePath: filePath,
                line: line,
                column: column
            )
            let concrete = _ConcreteModelTestScope(tester: tester)
            slot.register(concrete, at: fileAndLine)
            return tester.model
        }
        let (model, anchor) = _returningAnchor(function: "withAnchor()", withDependencies: dependencies)
        model.access!.retainedObject = anchor
        return model
    }

    /// Anchors and activates the model, returning the anchor separately for explicit lifetime control.
    ///
    /// Use `returningAnchor()` when you need to control the anchor's lifetime independently — the
    /// model hierarchy stays alive as long as you hold the returned `ModelAnchor`.
    ///
    ///     let (model, anchor) = AppModel().returningAnchor()
    ///     AppView(model: model)
    ///
    /// Or if you need to override some dependencies:
    ///
    ///     let (model, anchor) = AppModel().returningAnchor {
    ///        $0.uuid = .incrementing
    ///        $0.locale = Locale(identifier: "en_US")
    ///     }
    ///
    /// - Parameters:
    ///   - options: Options for the anchored hierarchy, such as `.singleOwnership`.
    ///   - dependencies: A closure for overriding dependencies that will be accessed by the model.
    func returningAnchor(options: ModelOption = [], withDependencies dependencies: @escaping (inout ModelDependencies) -> Void = { _ in }) -> (model: Self, anchor: ModelAnchor<Self>) {
        _returningAnchor(function: "returningAnchor()", options: options, withDependencies: dependencies)
    }

    @available(*, deprecated, renamed: "withAnchor(options:withDependencies:fileID:filePath:line:column:)", message: "function: is no longer used; remove the argument.")
    func withAnchor(
        function: String,
        options: ModelOption = [],
        withDependencies dependencies: @escaping (inout ModelDependencies) -> Void = { _ in },
        fileID: StaticString = #fileID,
        filePath: StaticString = #filePath,
        line: UInt = #line,
        column: UInt = #column
    ) -> Self {
        withAnchor(options: options, withDependencies: dependencies, fileID: fileID, filePath: filePath, line: line, column: column)
    }

    @available(*, deprecated, renamed: "returningAnchor(options:withDependencies:)", message: "function: is no longer used; remove the argument.")
    func returningAnchor(function: String, options: ModelOption = [], withDependencies dependencies: @escaping (inout ModelDependencies) -> Void = { _ in }) -> (model: Self, anchor: ModelAnchor<Self>) {
        returningAnchor(options: options, withDependencies: dependencies)
    }
}

extension Model {
    func _returningAnchor(function: String, options: ModelOption = [], withDependencies dependencies: @escaping (inout ModelDependencies) -> Void = { _ in }) -> (model: Self, anchor: ModelAnchor<Self>) {
        assertInitialState(function: function)
        let context = ModelOption.$current.withValue(ModelOption.current.union(options)) {
            Context(model: self, lock: LockOrder.makeLock(.tree), dependencies: dependencies, parent: nil)
        }
        var model = self
        model.withContextAdded(context: context)
        // Call onActivate() directly on the context rather than traversing via activate()
        // on context.model. Context.onActivate() uses allChildren directly and invokes
        // pendingActivation for the model's own onActivate() with correct let values.
        _ = context.onActivate()
        model.modelContext = _ModelContext(context: context)
        model.modelContext.access = self.access ?? ModelAccess(useWeakReference: false)
        return (model, ModelAnchor(context: context))
    }

}

public class ModelAnchor<M: Model>: @unchecked Sendable {
    fileprivate var context: Context<M>

    fileprivate init(context: Context<M>) {
        self.context = context
    }

    deinit {
        context.onRemoval()
    }
}
