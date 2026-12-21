import Testing
import Foundation
@testable import SwiftModel
import ConcurrencyExtras
import Dependencies

// WASI has neither `Thread` nor `DispatchSemaphore`, and no second thread to deadlock with.
#if !os(WASI)

/// A dependency model is set up and activated with the model tree's lock held
/// (`AnyContext.dependency(for:)`). What its `onActivate()` does can need the test's
/// `TestAccess` lock, which a writer on another thread takes *before* the tree's lock. Taken
/// after it here, the test body and the model's own tasks deadlocked: a downstream app's
/// tests stalled on 1.10.0–1.10.3 until xcodebuild's 180 s allowance killed them.
///
/// So the setup takes the test's lock first. The deadlock needs a racing writer; the test
/// checks the invariant instead: during the activation, another thread finds the test's lock
/// held.
@Model private struct ActivatingDependency: Sendable {
    var ticks = 0

    func onActivate() {
        ActivationProbe.duringActivation?()
        ticks += 1
        node.task {}
    }
}

private enum ActivationProbe {
    @TaskLocal static var duringActivation: (@Sendable () -> Void)?
}

extension ActivatingDependency: DependencyKey {
    static let liveValue = ActivatingDependency()
    static let testValue = ActivatingDependency()
}

extension DependencyValues {
    fileprivate var activatingDependency: ActivatingDependency {
        get { self[ActivatingDependency.self] }
        set { self[ActivatingDependency.self] = newValue }
    }
}

@Model private struct DependencyHost: Sendable {
    /// Resolves the dependency on first use, as `node.someDependency` in model code does.
    func resolveByKeyPath() -> Int { node.activatingDependency.ticks }
    func resolveByType() -> Int { node[ActivatingDependency.self].ticks }
}

@Suite
struct RacyReadsLockOrderTests {
    @Test(arguments: [false, true])
    func activatingADependencyHoldsTheTestLockFirst(byType: Bool) {
        let tester = ModelTester(DependencyHost(), exhaustivity: .off)
        let host = tester.model
        let testLock = tester.access.lock
        let heldDuringActivation = LockIsolated<Bool?>(nil)
        ActivationProbe.$duringActivation.withValue({
            heldDuringActivation.setValue(CreationHandleTransactionLockTests.isHeldByAnotherThread(testLock))
        }) {
            #expect((byType ? host.resolveByType() : host.resolveByKeyPath()) == 1)
        }
        #expect(heldDuringActivation.value == true)
    }
}
#endif
