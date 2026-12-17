import Testing
import ConcurrencyExtras
@testable import SwiftModel
import SwiftModel
import Dependencies

/// Pins the lifetime Dependencies.md documents for a dependency model: a default one lives
/// at the root until the root goes, an injected one goes with the model it was injected into.
/// The same in both ownership modes.
@Suite(.modelTesting(exhaustivity: .off), .serialized)
struct DependencyModelLifetimeTests {
    @Test(arguments: [false, true]) func defaultDependencyOutlivesItsLastReader(singleOwnership: Bool) async throws {
        lifetimeEvents.setValue([])
        let model = LifetimeRoot().withAnchor(options: singleOwnership ? [.singleOwnership] : [])
        try await waitUntil(lifetimeEvents.value == ["activate"])

        model.reader = nil
        await settle()
        #expect(lifetimeEvents.value == ["activate"])
    }

    @Test(arguments: [false, true]) func injectedDependencyGoesWithItsHost(singleOwnership: Bool) async throws {
        lifetimeEvents.setValue([])
        let model = LifetimeRoot(reader: nil).withAnchor(options: singleOwnership ? [.singleOwnership] : [])
        model.reader = LifetimeReader().withDependencies { $0.lifetimeService = LifetimeService() }
        try await waitUntil(lifetimeEvents.value == ["activate"])

        model.reader = nil
        try await waitUntil(lifetimeEvents.value == ["activate", "deactivate"])
    }
}

private let lifetimeEvents = LockIsolated<[String]>([])

@Model private struct LifetimeService {
    var value = 0

    func onActivate() {
        lifetimeEvents.withValue { $0.append("activate") }
        node.onCancel { lifetimeEvents.withValue { $0.append("deactivate") } }
    }
}

extension LifetimeService: DependencyKey {
    static var liveValue: LifetimeService { LifetimeService() }
    static var testValue: LifetimeService { LifetimeService() }
}

extension DependencyValues {
    fileprivate var lifetimeService: LifetimeService {
        get { self[LifetimeService.self] }
        set { self[LifetimeService.self] = newValue }
    }
}

@Model private struct LifetimeReader {
    func onActivate() { _ = node.lifetimeService.value }
}

@Model private struct LifetimeRoot {
    var reader: LifetimeReader? = LifetimeReader()
}
