#if canImport(Dispatch)
import Foundation
import Testing
@testable import SwiftModel

/// `require` must take its verdict from the test executor, as `expect` does: while the model
/// is still working it waits, however long the work takes. Here a task is busy before it
/// writes the value.
@Test(.modelTesting) func requireWaitsForABusyWriter() async throws {
    guard #available(macOS 15.0, iOS 18.0, tvOS 18.0, watchOS 11.0, *) else { return }
    try await TestAccessOverrides.$expectGraceNanoseconds.withValue(50_000_000) {
        let model = SlowWriterModel().withAnchor()
        let value = try await require(model.value)
        #expect(value == 1)
    }
}

/// The other half of the verdict: a `require` that can never be met still fails,
/// at the drive's fixpoint, instead of waiting out the far-out hang deadline.
@Test(.modelTesting) func requireFailsAtFixpointWhenNeverMet() async {
    let model = SlowWriterModel(writes: false).withAnchor()
    await withKnownIssue {
        _ = try await require(model.value)
    }
}

@Model private struct SlowWriterModel {
    var value: Int? = nil
    var writes = true

    func onActivate() {
        guard writes else { return }
        node.task {
            // Busy, not parked: a running job keeps the drive from reaching a
            // fixpoint, though the task is busy for longer than the grace.
            blockThread(seconds: 0.3)
            value = 1
        }
    }
}

/// Synchronous so it can block from inside the async task body.
private func blockThread(seconds: Double) {
    Thread.sleep(forTimeInterval: seconds)
}
#endif
