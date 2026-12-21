import Testing
import Foundation
@testable import SwiftModel

private func blockThread(_ seconds: Double) { Thread.sleep(forTimeInterval: seconds) }
@MainActor private func blockMainThread(_ seconds: Double, times: Int) async {
    for _ in 0..<times {
        blockThread(seconds)
        await Task.yield()
    }
}
@MainActor private func visitMainActor() async { await Task.yield() }

@Model private struct MainActorWorkModel {
    enum Kind: CaseIterable { case onMainActor, visitsMainActor }
    var done = 0

    func start(_ kind: Kind) {
        switch kind {
        case .onMainActor: node.task { @MainActor in await Task.yield(); done += 1 }
        case .visitsMainActor: node.task { await visitMainActor(); done += 1 }
        }
    }
}

/// Main-actor jobs can't be counted, so a wait goes through the main queue before it decides
/// the model is done, instead of trusting a silence that a busy main thread also produces.
@Suite(.modelTesting(exhaustivity: .off), .serialized)
struct SettleMainActorTests {
    @Test(arguments: MainActorWorkModel.Kind.allCases)
    private func settleWaitsForABusyMainThread(_ kind: MainActorWorkModel.Kind) async {
        let model = MainActorWorkModel().withAnchor()
        await settle()
        async let busy: Void = blockMainThread(0.15, times: 6)
        await visitMainActor()   // the main thread is taken from here on
        model.start(kind)
        await settle()
        #expect(model.done == 1)
        await busy
    }

    /// A failing `expect` judges the same way, after a longer silence.
    @Test func expectWaitsForABusyMainThread() async {
        await TestAccessOverrides.$expectGraceNanoseconds.withValue(30_000_000) {
            let model = MainActorWorkModel().withAnchor()
            await settle()
            async let busy: Void = blockMainThread(0.15, times: 6)
            await visitMainActor()
            model.start(.onMainActor)
            await expect(model.done == 1)
            await busy
        }
    }

    @Test func requireWaitsForABusyMainThread() async throws {
        try await TestAccessOverrides.$expectGraceNanoseconds.withValue(30_000_000) {
            let model = MainActorWorkModel().withAnchor()
            await settle()
            async let busy: Void = blockMainThread(0.15, times: 6)
            await visitMainActor()
            model.start(.onMainActor)
            let done = try await require(model.done == 1 ? model.done : nil)
            #expect(done == 1)
            await busy
        }
    }

    @Test func passingThroughTheMainQueueCanBeCancelled() async {
        async let busy: Void = blockMainThread(0.5, times: 1)
        await visitMainActor()
        let task = Task { await TestAccess<MainActorWorkModel>._passThroughMainQueue() }
        task.cancel()
        await task.value
        await busy
    }
}
