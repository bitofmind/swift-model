import Testing
@testable import SwiftModel
import Dependencies

// Dependency models under `ModelOption.singleOwnership`: readers are never parents, a default
// one sits at the root, and an injected one sits between the injecting model's parent and
// that model, configured by the layers up to and including the one that injected it and
// kept alive by the models that injected it.

private struct SODFlavor: DependencyKey, Sendable {
    var name: String
    static let liveValue = SODFlavor(name: "default")
    static let testValue = SODFlavor(name: "default")
}

private func typeNames(_ models: [any Model]) -> [String] {
    models.map { String(describing: type(of: $0)) }
}

private func issueText(_ issue: Issue) -> String {
    issue.comments.map(\.rawValue).joined()
}

private struct SODToneKey: DependencyKey, Sendable {
    static let liveValue = "default"
    static let testValue = "default"
}
extension DependencyValues {
    fileprivate var sodTone: String {
        get { self[SODToneKey.self] }
        set { self[SODToneKey.self] = newValue }
    }
}

// MARK: - Default dependency models

@Model private struct SODDefaultService {
    var count = 0
    var flavor: String { node[SODFlavor.self].name }
}
extension SODDefaultService: DependencyKey {
    static let liveValue = SODDefaultService()
    static let testValue = SODDefaultService()
}
@Model private struct SODDefaultUser {
    let id: String
    @ModelDependency var service: SODDefaultService
}
@Model private struct SODDefaultRoot { var users: [SODDefaultUser] = [] }

/// Its default is read by two hierarchies that are alive at the same time.
@Model private struct SODTwiceService {
    var activations = 0
    var flavor: String { node[SODFlavor.self].name }
    func onActivate() { activations += 1 }
}
extension SODTwiceService: DependencyKey {
    static let liveValue = SODTwiceService()
    static let testValue = SODTwiceService()
}
@Model private struct SODTwiceUser {
    let id: String
    @ModelDependency var service: SODTwiceService
}
@Model private struct SODTwiceRoot { var users: [SODTwiceUser] = [] }

// MARK: - Injected dependency models

@Model private struct SODInjectedService {
    var count = 0
    var flavor: String { node[SODFlavor.self].name }
}
extension SODInjectedService: DependencyKey {
    static let liveValue = SODInjectedService()
    static let testValue = SODInjectedService()
}
@Model private struct SODInjectedUser {
    let id: String
    @ModelDependency var service: SODInjectedService
}
@Model private struct SODInjectedRoot { var users: [SODInjectedUser] = [] }

@Model private struct SODSharedService { var count = 0 }
extension SODSharedService: DependencyKey {
    static let liveValue = SODSharedService()
    static let testValue = SODSharedService()
}
@Model private struct SODSharedUser {
    let id: String
    @ModelDependency var service: SODSharedService
}
@Model private struct SODSharedRoot { var users: [SODSharedUser] = [] }

@Model private struct SODLaterService { var count = 0 }
extension SODLaterService: DependencyKey {
    static let liveValue = SODLaterService()
    static let testValue = SODLaterService()
}
@Model private struct SODLaterUser {
    let id: String
    @ModelDependency var service: SODLaterService
}
@Model private struct SODLaterRoot { var users: [SODLaterUser] = [] }

@Model private struct SODMeetService {
    var flavor: String { node[SODFlavor.self].name }
    var tone: String { node.sodTone }
}
extension SODMeetService: DependencyKey {
    static let liveValue = SODMeetService()
    static let testValue = SODMeetService()
}
@Model private struct SODMeetUser {
    let id: String
    @ModelDependency var service: SODMeetService
}
@Model private struct SODMeetGroup { var users: [SODMeetUser] = [] }
@Model private struct SODMeetRoot { var groups: [SODMeetGroup] = [] }

@Model private struct SODStoredService { var count = 0 }
extension SODStoredService: DependencyKey {
    static let liveValue = SODStoredService()
    static let testValue = SODStoredService()
}
@Model private struct SODStoredUser {
    let id: String
    @ModelDependency var service: SODStoredService
}
@Model private struct SODStoredRoot {
    var users: [SODStoredUser] = []
    var held: SODStoredService? = nil
}

// A dependency model that reads another injected beside it.
@Model private struct SODInner { var value = "default" }
extension SODInner: DependencyKey {
    static let liveValue = SODInner()
    static let testValue = SODInner()
}
@Model private struct SODOuter {
    @ModelDependency var inner: SODInner
}
extension SODOuter: DependencyKey {
    static let liveValue = SODOuter()
    static let testValue = SODOuter()
}
@Model private struct SODOuterUser {
    let id: String
    @ModelDependency var outer: SODOuter
}
@Model private struct SODOuterRoot { var users: [SODOuterUser] = [] }

struct SingleOwnershipDependencyTests {
    @Test func aDefaultDependencyModelIsConfiguredByTheRoot() {
        let root = SODDefaultRoot().withAnchor(options: .singleOwnership) {
            $0[SODFlavor.self] = SODFlavor(name: "root")
        }
        root.users.append(SODDefaultUser(id: "a").withDependencies { $0[SODFlavor.self] = SODFlavor(name: "A") })
        let service = root.users[0].service

        // Read first below an override, it still takes the root's dependencies.
        #expect(service.flavor == "root")
        // Its only parent is the root; the reader is not one.
        #expect(typeNames(service.node.mapHierarchy(for: .ancestors) { $0 }) == ["SODDefaultRoot"])

        // It lives until the root goes, not until its last reader goes.
        root.users.removeAll()
        #expect(service.node.isAlive)
    }

    @Test func anInjectedDependencyModelSitsBesideItsInjector() {
        let root = SODInjectedRoot().withAnchor(options: .singleOwnership)
        root.users.append(
            SODInjectedUser(id: "a")
                .withDependencies {
                    $0[SODFlavor.self] = SODFlavor(name: "A")
                    $0[SODInjectedService.self] = SODInjectedService()
                }
                .withDependencies { $0[SODFlavor.self] = SODFlavor(name: "later") }
        )
        let user = root.users[0]
        let service = user.service

        // The user sees every layer; the service the layers up to and including its own.
        #expect(user.node[SODFlavor.self].name == "later")
        #expect(service.flavor == "A")
        // It sits at the user's parent, not under the user.
        #expect(typeNames(service.node.mapHierarchy(for: .ancestors) { $0 }) == ["SODInjectedRoot"])

        // It lives as long as the model that injected it.
        root.users.removeAll()
        #expect(!service.node.isAlive)
    }

    @Test func oneInstanceInjectedInSeveralModelsLivesWhileAnyOfThem() {
        let root = SODSharedRoot().withAnchor(options: .singleOwnership)
        let shared = SODSharedService()
        root.users.append(contentsOf: [
            SODSharedUser(id: "a").withDependencies { $0[SODSharedService.self] = shared },
            SODSharedUser(id: "b").withDependencies { $0[SODSharedService.self] = shared },
        ])
        let service = root.users[0].service
        service.count += 1
        #expect(root.users[1].service.count == 1)
        #expect(typeNames(service.node.mapHierarchy(for: .ancestors) { $0 }) == ["SODSharedRoot"])

        root.users.removeFirst()
        #expect(service.node.isAlive)
        root.users.removeAll()
        #expect(!service.node.isAlive)
    }

    @Test func injectingALiveInstanceLaterOnlyRefersToIt() {
        let root = SODLaterRoot().withAnchor(options: .singleOwnership)
        root.users.append(SODLaterUser(id: "a").withDependencies { $0[SODLaterService.self] = SODLaterService() })
        let service = root.users[0].service
        root.users.append(SODLaterUser(id: "b").withDependencies { $0[SODLaterService.self] = service })
        service.count += 1
        #expect(root.users[1].service.count == 1)

        // Only the model that injected it in the change that created it keeps it alive.
        root.users.removeFirst()
        #expect(!service.node.isAlive)
    }

    @Test func oneInstanceInjectedInSeveralModelsIsConfiguredWhereTheyMeet() {
        let root = SODMeetRoot().withAnchor(options: .singleOwnership) {
            $0[SODFlavor.self] = SODFlavor(name: "root")
        }
        let shared = SODMeetService()
        root.groups.append(
            SODMeetGroup(users: [
                SODMeetUser(id: "a").withDependencies {
                    $0[SODFlavor.self] = SODFlavor(name: "A")
                    $0[SODMeetService.self] = shared
                },
                SODMeetUser(id: "b").withDependencies {
                    $0[SODFlavor.self] = SODFlavor(name: "B")
                    $0[SODMeetService.self] = shared
                },
            ])
            .withDependencies { $0[SODFlavor.self] = SODFlavor(name: "group") }
        )
        let service = root.groups[0].users[0].service
        #expect(root.groups[0].users[1].service.node.modelID == service.node.modelID)
        // The users meet at the group: it is hosted and configured there, without the
        // users' own layers. Reading a key one of them overrides is reported, once.
        withKnownIssue {
            #expect(service.flavor == "group")
        } matching: { issue in
            issueText(issue).contains("reads SODFlavor, which SODMeetUser overrides")
        }
        #expect(service.flavor == "group")
        #expect(typeNames(service.node.mapHierarchy(for: .ancestors) { $0 }) == ["SODMeetGroup", "SODMeetRoot"])
        // Injected by one model, it is configured by that model's layer.
        root.groups[0].users.append(SODMeetUser(id: "c").withDependencies {
            $0[SODFlavor.self] = SODFlavor(name: "C")
            $0[SODMeetService.self] = SODMeetService()
        })
        #expect(root.groups[0].users[2].service.flavor == "C")
    }

    @Test func instancesSharedAcrossTheAnchorMeetAtTheirCommonAncestor() {
        let shared = SODMeetService()
        let root = SODMeetRoot(groups: [
            SODMeetGroup(users: [SODMeetUser(id: "a").withDependencies { $0[SODMeetService.self] = shared }]),
            SODMeetGroup(users: [SODMeetUser(id: "b").withDependencies { $0[SODMeetService.self] = shared }])
                .withDependencies { $0[SODFlavor.self] = SODFlavor(name: "second") },
        ]).withAnchor(options: .singleOwnership) {
            $0[SODFlavor.self] = SODFlavor(name: "root")
        }
        let service = root.groups[1].users[0].service
        #expect(root.groups[0].users[0].service.node.modelID == service.node.modelID)
        // The second group, between an injector and where they meet, overrides it.
        withKnownIssue {
            #expect(service.flavor == "root")
        } matching: { issue in
            issueText(issue).contains("reads SODFlavor, which SODMeetGroup overrides")
        }
        #expect(typeNames(service.node.mapHierarchy(for: .ancestors) { $0 }) == ["SODMeetRoot"])
    }

    @Test func aSharedInstanceReadingAKeyPathItsInjectorOverridesIsReported() {
        let root = SODMeetRoot().withAnchor(options: .singleOwnership)
        let shared = SODMeetService()
        root.groups.append(SODMeetGroup(users: [
            SODMeetUser(id: "a").withDependencies {
                $0.sodTone = "A"
                $0[SODMeetService.self] = shared
            },
            SODMeetUser(id: "b").withDependencies { $0[SODMeetService.self] = shared },
        ]))
        let service = root.groups[0].users[0].service
        // Not overridden between the injectors and where they meet: not reported.
        #expect(service.flavor == "default")
        withKnownIssue {
            #expect(service.tone == "default")
        } matching: { issue in
            issueText(issue).contains("which SODMeetUser overrides")
        }
    }

    @Test func aSharedInstanceSeesItsOwnOverrides() {
        let root = SODMeetRoot().withAnchor(options: .singleOwnership)
        let shared = SODMeetService().withDependencies { $0[SODFlavor.self] = SODFlavor(name: "own") }
        root.groups.append(SODMeetGroup(users: [
            SODMeetUser(id: "a").withDependencies {
                $0[SODFlavor.self] = SODFlavor(name: "A")
                $0[SODMeetService.self] = shared
            },
            SODMeetUser(id: "b").withDependencies { $0[SODMeetService.self] = shared },
        ]))
        #expect(root.groups[0].users[0].service.flavor == "own")
    }

    @Test func anInjectedDependencyModelSeesTheOnesInjectedBesideIt() {
        let root = SODOuterRoot().withAnchor(options: .singleOwnership)
        root.users.append(SODOuterUser(id: "a").withDependencies {
            $0[SODInner.self] = SODInner(value: "beside")
            $0[SODOuter.self] = SODOuter()
        })
        #expect(root.users[0].outer.inner.value == "beside")
    }

    @Test func storingAnInjectedDependencyModelInAPropertyOnlyRefersToIt() {
        let root = SODStoredRoot().withAnchor(options: .singleOwnership)
        root.users.append(SODStoredUser(id: "a").withDependencies { $0[SODStoredService.self] = SODStoredService() })
        let service = root.users[0].service
        root.held = service
        // One parent link: its host. The property is not one.
        #expect(service.context?.parents.count == 1)
        root.held?.count += 1
        #expect(service.count == 1)

        // The model that injected it decides its lifetime, not the property.
        root.users.removeAll()
        #expect(!service.node.isAlive)
        #expect(root.held?.node.isAlive == false)
        root.held = nil
    }

    @Test func storingADefaultDependencyModelInAPropertyOnlyRefersToIt() {
        let root = SODStoredRoot(users: [SODStoredUser(id: "a")]).withAnchor(options: .singleOwnership)
        let service = root.users[0].service
        root.held = service
        #expect(service.context?.parents.count == 1)
        root.held = nil
        #expect(service.node.isAlive)
    }

    /// The static default is one instance, so the second hierarchy finds it in use and takes a
    /// copy. The copy is a default like the first one, not an injected instance: it activates
    /// at once and takes the root's dependencies.
    @Test func aDefaultDependencyModelActivatesInASecondHierarchy() {
        func anchor(_ name: String) -> SODTwiceRoot {
            SODTwiceRoot(users: [
                SODTwiceUser(id: "a").withDependencies { $0[SODFlavor.self] = SODFlavor(name: "reader") },
                SODTwiceUser(id: "b"),
            ]).withAnchor(options: .singleOwnership) {
                $0[SODFlavor.self] = SODFlavor(name: name)
            }
        }
        let first = anchor("first")
        let second = anchor("second")
        for (root, name) in [(first, "first"), (second, "second")] {
            let service = root.users[0].service
            #expect(service.activations == 1)
            #expect(service.flavor == name)
            #expect(root.users[1].service.node.modelID == service.node.modelID)
            #expect(root.users[1].service.activations == 1)
            #expect(typeNames(service.node.mapHierarchy(for: .ancestors) { $0 }) == ["SODTwiceRoot"])
        }
        #expect(first.users[0].service.node.modelID != second.users[0].service.node.modelID)

        // Neither goes with a model that read it.
        second.users.removeAll()
        second.users.append(SODTwiceUser(id: "c"))
        #expect(second.users[0].service.activations == 1)
    }
}
