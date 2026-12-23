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

    /// A running task of an injected dependency model holds the tree's dependencies, so they
    /// are freed only if the model is removed, and its task cancelled, with the root. Under
    /// single ownership the root is both the host and the holder of what it injects.
    @Test(arguments: [false, true]) func droppingTheRootFreesItsDependencies(singleOwnership: Bool) async throws {
        let isFreed = LockIsolated(false)
        do {
            let resource = LifetimeResource(isFreed: isFreed)
            let (root, anchor) = LifetimeRoot(reader: nil).returningAnchor(options: singleOwnership ? [.singleOwnership] : []) {
                $0.lifetimeResource = resource
                $0.lifetimeListener = LifetimeListener()
            }
            withExtendedLifetime((root, anchor)) {}
        }
        try await waitUntil(isFreed.value)
    }

    /// Two models injected at the root, each reading the other: whichever is removed first,
    /// the other's teardown reaches it again. Recorded as links both ways, the reads would
    /// close a loop that walks up and down the tree never leave.
    @Test(arguments: [false, true]) func rootDependenciesReadingEachOtherGoWithTheRoot(singleOwnership: Bool) {
        let removals = LockIsolated<[String]>([])
        do {
            let (root, anchor) = LifetimeRoot(reader: nil).returningAnchor(options: singleOwnership ? [.singleOwnership] : []) {
                $0.lifetimePeerA = LifetimePeerA(removals: removals)
                $0.lifetimePeerB = LifetimePeerB(removals: removals)
            }
            root.node.lifetimePeerA.readPeer()
            root.node.lifetimePeerB.readPeer()
            withExtendedLifetime((root, anchor)) {}
        }
        #expect(removals.value.sorted() == ["A", "B"])
    }

    /// The walks down the tree end when two dependency models read each other, and both
    /// still see each other's changes.
    @Test(arguments: [false, true]) func walksEndWhenDependenciesReadEachOther(singleOwnership: Bool) throws {
        let (root, anchor) = LifetimeRoot(reader: nil).returningAnchor(options: singleOwnership ? [.singleOwnership] : [])
        defer { withExtendedLifetime(anchor) {} }
        let (a, b) = (root.node.lifetimePeerA, root.node.lifetimePeerB)
        a.readPeer()
        b.readPeer()

        let context = try #require(root.context)
        #expect(context.activeTasks.isEmpty)
        #expect(!context.hasPendingStartTask)
        #expect(!context.modificationCounts.isEmpty)
        let modifications = root.observeModifications()
        withExtendedLifetime(modifications) {
            a.value = 1
            b.value = 2
        }
        #expect(b.node.lifetimePeerA.value == 1)
        #expect(a.node.lifetimePeerB.value == 2)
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

private final class LifetimeResource: Sendable, DependencyKey {
    static let liveValue = LifetimeResource(isFreed: LockIsolated(false))
    static let testValue = LifetimeResource(isFreed: LockIsolated(false))

    let isFreed: LockIsolated<Bool>
    init(isFreed: LockIsolated<Bool>) { self.isFreed = isFreed }
    deinit { isFreed.setValue(true) }
}

@Model private struct LifetimeListener {
    var count = 0

    func onActivate() {
        node.forEach(AsyncStream<Int> { _ in }) { _ in count += 1 }
    }
}

extension LifetimeListener: DependencyKey {
    static var liveValue: LifetimeListener { LifetimeListener() }
    static var testValue: LifetimeListener { LifetimeListener() }
}

@Model private struct LifetimePeerA {
    let removals: LockIsolated<[String]>
    var value = 0

    func onActivate() { node.onCancel { [removals] in removals.withValue { $0.append("A") } } }
    func readPeer() { _ = node.lifetimePeerB.value }
}

extension LifetimePeerA: DependencyKey {
    static var liveValue: LifetimePeerA { LifetimePeerA(removals: LockIsolated([])) }
    static var testValue: LifetimePeerA { LifetimePeerA(removals: LockIsolated([])) }
}

@Model private struct LifetimePeerB {
    let removals: LockIsolated<[String]>
    var value = 0

    func onActivate() { node.onCancel { [removals] in removals.withValue { $0.append("B") } } }
    func readPeer() { _ = node.lifetimePeerA.value }
}

extension LifetimePeerB: DependencyKey {
    static var liveValue: LifetimePeerB { LifetimePeerB(removals: LockIsolated([])) }
    static var testValue: LifetimePeerB { LifetimePeerB(removals: LockIsolated([])) }
}

extension DependencyValues {
    fileprivate var lifetimeResource: LifetimeResource {
        get { self[LifetimeResource.self] }
        set { self[LifetimeResource.self] = newValue }
    }

    fileprivate var lifetimeListener: LifetimeListener {
        get { self[LifetimeListener.self] }
        set { self[LifetimeListener.self] = newValue }
    }

    fileprivate var lifetimePeerA: LifetimePeerA {
        get { self[LifetimePeerA.self] }
        set { self[LifetimePeerA.self] = newValue }
    }

    fileprivate var lifetimePeerB: LifetimePeerB {
        get { self[LifetimePeerB.self] }
        set { self[LifetimePeerB.self] = newValue }
    }
}
