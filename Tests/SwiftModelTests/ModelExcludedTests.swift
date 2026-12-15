import Dependencies
import Foundation
import Testing
@testable import SwiftModel

// `@ModelExcluded`, storage `excluded:` and the test-side `excluding:` / `including:`.

// MARK: - Storage keys

extension EnvironmentKeys {
    var exclWidth: EnvironmentStorage<Double> { .init(defaultValue: 1, excluded: .exhaustivity) }
    var exclShown: EnvironmentStorage<Int> { .init(defaultValue: 0) }
    var exclQuiet: EnvironmentStorage<Int> { .init(defaultValue: 0, excluded: .modifications) }
}

extension LocalKeys {
    var exclCounter: LocalStorage<Int> { .init(defaultValue: 0, excluded: .exhaustivity) }
    var exclPlain: LocalStorage<Int> { .init(defaultValue: 0) }
}

extension PreferenceKeys {
    var exclTotal: PreferenceStorage<Int> {
        .init(defaultValue: 0, key: "exclTotal", excluded: .exhaustivity) { $0 += $1 }
    }
    var exclQuietTotal: PreferenceStorage<Int> {
        .init(defaultValue: 0, key: "exclQuietTotal", excluded: .modifications) { $0 += $1 }
    }
}

// MARK: - Models

@Model struct ExclModel {
    var count = 0
    @ModelExcluded var log: [String] = []
    @ModelExcluded(.exhaustivity) var generation = 0

    func onActivate() {
        log.append("activated")
        generation += 1
    }

    func increment() {
        count += 1
        log.append("increment")
        generation += 1
    }

    func onlyBookkeeping() {
        log.append("bookkeeping")
    }

    func bookkeepingAndSibling() {
        log.append("both")
        count += 1
    }
}

@Model struct ExclObservedModel {
    @ModelExcluded var ticks = 0
    var seen = 0

    func onActivate() {
        node.forEach(Observed { ticks }) { value in
            seen = value
        }
    }
}

/// `noisy` is not excluded by the model; tests exclude it from the outside.
@Model struct ExclTestSideModel {
    var shown = 0
    var noisy = 0
    @ModelExcluded var bookkeeping = 0
}

@Model struct ExclStorageModel {
    var shown = 0

    func setWidth(_ value: Double) { node.environment.exclWidth = value }
    func setShown(_ value: Int) { node.environment.exclShown = value }
    func bumpCounter() { node.local.exclCounter += 1 }
    func bumpPlain() { node.local.exclPlain += 1 }
    func contribute(_ value: Int) { node.setPreference(\.exclTotal, value) }
}

@Model struct ExclServiceModel {
    var status = "idle"
}

extension ExclServiceModel: DependencyKey {
    static let liveValue = ExclServiceModel()
    static let testValue = ExclServiceModel()
}

@Model struct ExclConsumerModel {
    @ModelDependency var service: ExclServiceModel
}

// MARK: - Exhaustivity: @ModelExcluded

@Suite(.modelTesting)
struct ModelExcludedExhaustivityTests {
    @Test func unassertedWritesInActivateAndActionAreNotReported() async {
        let model = ExclModel().withAnchor()
        model.increment()
        model.onlyBookkeeping()
        await expect(model.count == 1)
    }

    @Test func expectOnExcludedPropertyStillWorks() async {
        let model = ExclModel().withAnchor()
        model.onlyBookkeeping()
        await expect(model.log == ["activated", "bookkeeping"])
        await expect(model.generation == 1)
    }

    @Test func nonExcludedSiblingIsStillReported() async {
        await withKnownIssue {
            let model = ExclModel().withAnchor()
            model.bookkeepingAndSibling()
            await expect(model.log.count == 2)
        }
    }

    @Test func excludedPropertyStaysObserved() async {
        let model = ExclObservedModel().withAnchor()
        model.ticks = 3
        await expect(model.seen == 3)
    }
}

@Suite(.modelTesting(exhaustivity: .adding(.transitions)))
struct ModelExcludedTransitionsTests {
    @Test func excludedWritesAreNotRequiredUnderTransitions() async {
        let model = ExclModel().withAnchor()
        model.increment()
        model.increment()
        await expect(model.count == 1)
        await expect(model.count == 2)
    }

    @Test func siblingTransitionsAreStillRequired() async {
        await withKnownIssue {
            let model = ExclModel().withAnchor()
            model.increment()
            model.increment()
            await expect(model.count == 2)
        }
    }
}

// MARK: - Exhaustivity: storage keys

@Suite(.modelTesting)
struct ModelExcludedStorageExhaustivityTests {
    @Test func excludedEnvironmentKeyIsNotReported() async {
        let model = ExclStorageModel().withAnchor()
        model.setWidth(5)
        await expect(model.node.environment.exclWidth == 5)
    }

    @Test func plainEnvironmentKeyIsStillReported() async {
        await withKnownIssue {
            let model = ExclStorageModel().withAnchor()
            model.setShown(5)
            await expect(model.shown == 0)
        }
    }

    @Test func excludedLocalKeyIsNotReported() async {
        let model = ExclStorageModel().withAnchor()
        model.bumpCounter()
        await expect(model.shown == 0)
    }

    @Test func plainLocalKeyIsStillReported() async {
        await withKnownIssue {
            let model = ExclStorageModel().withAnchor()
            model.bumpPlain()
            await expect(model.shown == 0)
        }
    }

    @Test func excludedPreferenceKeyIsNotReported() async {
        let model = ExclStorageModel().withAnchor()
        model.contribute(4)
        await expect(model.shown == 0)
    }

    @Test func excludedKeyOnADependencyModelIsNotReported() async {
        let model = ExclConsumerModel().withAnchor()
        model.service.node.local.exclCounter += 1
        await expect(model.service.status == "idle")
    }

    @Test func plainKeyOnADependencyModelIsStillReported() async {
        await withKnownIssue {
            let model = ExclConsumerModel().withAnchor()
            model.service.node.local.exclPlain += 1
            await expect(model.service.status == "idle")
        }
    }

    @Test func excludedDoesNotChangeKeyIdentity() {
        let excluded = EnvironmentKeys().exclWidth
        #expect(excluded == EnvironmentKeys().exclWidth)
        #expect(excluded.storage.excluded == .exhaustivity)
    }
}

// MARK: - Test-side excluding: / including:

@Suite(.modelTesting(excluding: \ExclTestSideModel.noisy, \EnvironmentKeys.exclShown))
struct ModelExcludedSuiteLevelTests {
    @Test func suiteExcludingHidesAProperty() async {
        let model = ExclTestSideModel().withAnchor()
        model.noisy = 3
        model.shown = 1
        await expect(model.shown == 1)
    }

    @Test func suiteExcludingHidesAStorageKey() async {
        let model = ExclStorageModel().withAnchor()
        model.setShown(7)
        await expect(model.shown == 0)
    }

    @Test func excludingDoesNotHideOtherProperties() async {
        await withKnownIssue {
            let model = ExclTestSideModel().withAnchor()
            model.shown = 1
            model.noisy = 1
            await expect(model.noisy == 1)
        }
    }

    @Test(.modelTesting(including: \ExclTestSideModel.noisy))
    func testIncludingOverridesSuiteExcluding() async {
        await withKnownIssue {
            let model = ExclTestSideModel().withAnchor()
            model.noisy = 3
            model.shown = 1
            await expect(model.shown == 1)
        }
    }

    @Test(.modelTesting(excluding: \ExclTestSideModel.shown))
    func testExcludingComposesWithSuiteExcluding() async {
        let model = ExclTestSideModel().withAnchor()
        model.noisy = 3
        model.shown = 1
        await expect(model.bookkeeping == 0)
    }

    @Test func blockIncludingOverridesSuiteExcluding() async {
        await withKnownIssue {
            let model = ExclTestSideModel().withAnchor()
            await withExhaustivity(including: \ExclTestSideModel.noisy) {
                model.noisy = 3
                await expect(model.shown == 0)
            }
        }
    }

    @Test func blockExclusionIsRemovedAfterTheBlock() async {
        let model = ExclTestSideModel().withAnchor()
        await withExhaustivity(excluding: \ExclTestSideModel.shown) {
            model.shown = 1
            await expect(model.bookkeeping == 0)
        }
        await withKnownIssue {
            model.shown = 2
            await expect(model.bookkeeping == 0)
        }
    }
}

extension ModelExcludedSuiteLevelTests {
    @Test func withModelTestingInheritsSuiteExclusions() async {
        await withModelTesting {
            let model = ExclTestSideModel().withAnchor()
            model.noisy = 3
            model.shown = 1
            await expect(model.shown == 1)
        }
    }

    @Test func withModelTestingIncludingOverridesSuiteExcluding() async {
        await withKnownIssue {
            await withModelTesting(including: [\ExclTestSideModel.noisy]) {
                let model = ExclTestSideModel().withAnchor()
                model.noisy = 3
                model.shown = 1
                await expect(model.shown == 1)
            }
        }
    }
}

struct ModelExcludedWithModelTestingTests {
    @Test func excludingHidesAProperty() async {
        await withModelTesting(excluding: [\ExclTestSideModel.noisy]) {
            let model = ExclTestSideModel().withAnchor()
            model.noisy = 3
            model.shown = 1
            await expect(model.shown == 1)
        }
    }

    @Test func excludingWithAModifier() async {
        await withModelTesting(exhaustivity: .full, excluding: [\ExclTestSideModel.noisy, \EnvironmentKeys.exclShown]) {
            let model = ExclTestSideModel().withAnchor()
            model.noisy = 3
            model.shown = 1
            await expect(model.shown == 1)
        }
    }

    @Test func includingOverridesTheAttribute() async {
        await withKnownIssue {
            await withModelTesting(including: [\ExclTestSideModel.bookkeeping]) {
                let model = ExclTestSideModel().withAnchor()
                model.bookkeeping = 1
                model.shown = 1
                await expect(model.shown == 1)
            }
        }
    }

    @Test func withoutExclusionsReportsTheWrite() async {
        await withKnownIssue {
            await withModelTesting {
                let model = ExclTestSideModel().withAnchor()
                model.noisy = 3
                model.shown = 1
                await expect(model.shown == 1)
            }
        }
    }
}

@Suite(.modelTesting)
struct ModelExcludedTestLevelTests {
    @Test(.modelTesting(excluding: \ExclTestSideModel.noisy))
    func testExcludingAProperty() async {
        let model = ExclTestSideModel().withAnchor()
        model.noisy = 3
        model.shown = 1
        await expect(model.shown == 1)
    }

    @Test(.modelTesting(including: \ExclTestSideModel.bookkeeping))
    func testIncludingOverridesTheAttribute() async {
        await withKnownIssue {
            let model = ExclTestSideModel().withAnchor()
            model.bookkeeping = 1
            model.shown = 1
            await expect(model.shown == 1)
        }
    }

    @Test(.modelTesting(including: \EnvironmentKeys.exclWidth))
    func testIncludingOverridesStorageExcluded() async {
        await withKnownIssue {
            let model = ExclStorageModel().withAnchor()
            model.setWidth(5)
            await expect(model.shown == 0)
        }
    }

    @Test func blockExcludingOverridesNothingByDefault() async {
        await withKnownIssue {
            let model = ExclTestSideModel().withAnchor()
            model.noisy = 1
            await expect(model.shown == 0)
        }
    }

    @Test func blockExcludingHidesAPropertyInsideTheBlock() async {
        let model = ExclTestSideModel().withAnchor()
        await withExhaustivity(excluding: \ExclTestSideModel.noisy) {
            model.noisy = 5
            await expect(model.shown == 0)
        }
    }

    @Test func blockIncludingOverridesTheAttribute() async {
        await withKnownIssue {
            let model = ExclTestSideModel().withAnchor()
            await withExhaustivity(including: \ExclTestSideModel.bookkeeping) {
                model.bookkeeping = 5
                await expect(model.shown == 0)
            }
        }
    }

    @Test func innermostBlockWins() async {
        await withKnownIssue {
            let model = ExclTestSideModel().withAnchor()
            await withExhaustivity(excluding: \ExclTestSideModel.noisy) {
                await withExhaustivity(including: \ExclTestSideModel.noisy) {
                    model.noisy = 5
                    await expect(model.shown == 0)
                }
            }
        }
    }

    @Test func blockExcludingCombinesWithAnExhaustivityModifier() async {
        let model = ExclTestSideModel().withAnchor()
        await withExhaustivity(.full, excluding: \ExclTestSideModel.noisy) {
            model.noisy = 5
            await expect(model.shown == 0)
        }
    }
}

// MARK: - A shared trait

extension Trait where Self == ModelTestingTrait {
    /// A project defines its standing exclusions once and applies them as one trait.
    static var exclAppDefaults: Self {
        .modelTesting(excluding: \ExclTestSideModel.noisy, \EnvironmentKeys.exclShown)
    }
}

@Suite(.exclAppDefaults)
struct ModelExcludedSharedTraitTests {
    @Test func sharedTraitExcludesAcrossModelsAndStorageKeys() async {
        let model = ExclTestSideModel().withAnchor()
        model.noisy = 2
        await expect(model.shown == 0)
    }

    @Test(.modelTesting(including: \ExclTestSideModel.noisy))
    func aTestCanStillOverrideTheSharedTrait() async {
        await withKnownIssue {
            let model = ExclTestSideModel().withAnchor()
            model.noisy = 2
            await expect(model.shown == 0)
        }
    }
}

// MARK: - Audit

@Model struct ExclAuditModel {
    var shown = 0
    @ModelExcluded var hidden = 0
    var viaTest = 0

    func setWidth() { node.environment.exclWidth = 9 }
}

@Suite(.modelTesting(exhaustivity: .off))
struct ModelExcludedAuditTests {
    @Test func auditRecordsWhichMechanismExcludedAWrite() async {
        let path = NSTemporaryDirectory() + "model-excluded-\(UUID().uuidString).jsonl"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let model = ExhaustivityAudit.$testConfiguration.withValue(.init(logPath: path)) {
            ExclAuditModel().withAnchor()
        }
        await withExhaustivity(excluding: \ExclAuditModel.viaTest) {
            model.shown = 1
            model.hidden = 1
            model.viaTest = 1
            model.setWidth()
            await settle()
        }

        let lines: [[String: Any]] = (try? String(contentsOfFile: path, encoding: .utf8))?
            .split(separator: "\n")
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] } ?? []
        func finding(_ property: String) -> [String: Any]? {
            lines.first { $0["model"] as? String == "ExclAuditModel" && $0["property"] as? String == property }
        }
        #expect(finding("hidden")?["excluded"] as? String == "attribute")
        #expect(finding("hidden")?["change"] as? String == "0 → 1")
        #expect(finding("viaTest")?["excluded"] as? String == "test")
        #expect(finding("environment.exclWidth")?["excluded"] as? String == "storage")
        // A reportable finding carries `excluded` as null.
        #expect(finding("shown") != nil)
        #expect(finding("shown")?["excluded"] is NSNull)
    }
}

// MARK: - Undo

@Model struct ExclUndoModel {
    var items: [String] = []
    @ModelExcluded(.undo) var draft = ""
    @ModelExcluded var scroll = 0
    @ModelExcluded(.modifications) var untracked = 0

    func onActivate() {
        node.trackUndo()
    }
}

@Model struct ExclUndoOnlyModel {
    var items: [String] = []
    @ModelExcluded(.undo) var draft = ""

    func onActivate() {
        // An explicit "only these" list is a stronger statement than the attribute.
        node.trackUndo(\.items, \.draft)
    }
}

@Model struct PrivateUndoModel {
    var items: [String] = []
    private var secret = 0
    @ModelExcluded(.undo) private var privateDraft = ""

    var secretValue: Int { secret }
    var privateDraftValue: String { privateDraft }
    func setSecret(_ value: Int) { secret = value }
    func setPrivateDraft(_ value: String) { privateDraft = value }

    func onActivate() {
        node.trackUndo()
    }
}

@Suite(.modelTesting(exhaustivity: .off))
struct ModelExcludedUndoTests {
    @Test func excludedPropertiesAreNotRecorded() async {
        let stack = ModelUndoStack()
        let model = ExclUndoModel().withAnchor { $0.undoSystem.backend = stack }

        model.draft = "typing"
        model.scroll = 40
        await expect(model.scroll == 40)
        #expect(!stack.canUndo)

        model.items = ["a"]
        await expect(model.items == ["a"])
        #expect(stack.canUndo)
    }

    @Test func undoDoesNotRevertExcludedProperties() async {
        let stack = ModelUndoStack()
        let model = ExclUndoModel().withAnchor { $0.undoSystem.backend = stack }

        model.items = ["a"]
        model.draft = "typing"
        await expect(model.items == ["a"])
        stack.undo()
        await expect(model.items == [])
        #expect(model.draft == "typing")
    }

    @Test func modificationsOnlyExclusionStillRecordsUndo() async {
        let stack = ModelUndoStack()
        let model = ExclUndoModel().withAnchor { $0.undoSystem.backend = stack }

        model.untracked = 3
        await expect(model.untracked == 3)
        #expect(stack.canUndo)
    }

    @Test func privatePropertiesAreRecorded() async {
        let stack = ModelUndoStack()
        let model = PrivateUndoModel().withAnchor { $0.undoSystem.backend = stack }

        model.setSecret(7)
        await expect(model.secretValue == 7)
        #expect(stack.canUndo)
        stack.undo()
        await expect(model.secretValue == 0)
    }

    @Test func privateExcludedPropertiesAreNotRecorded() async {
        let stack = ModelUndoStack()
        let model = PrivateUndoModel().withAnchor { $0.undoSystem.backend = stack }

        model.setPrivateDraft("typing")
        await expect(model.privateDraftValue == "typing")
        #expect(!stack.canUndo)
    }

    @Test func explicitOnlyListWinsOverTheAttribute() async {
        let stack = ModelUndoStack()
        let model = ExclUndoOnlyModel().withAnchor { $0.undoSystem.backend = stack }

        model.draft = "typing"
        await expect(model.draft == "typing")
        #expect(stack.canUndo)
    }
}

// MARK: - Modifications

@Model struct ExclModificationsModel {
    var content = 0
    @ModelExcluded(.modifications) var scroll = 0
    @ModelExcluded var everything = 0
    @ModelExcluded(.undo) var undoOnly = 0

    func onActivate() {
        node.forEach(observeModifications()) { _ in
            node.testResult.add("hit;")
        }
    }

    func setEnvironment(_ value: Int) { node.environment.exclQuiet = value }
    func setContribution(_ value: Int) { node.setPreference(\.exclQuietTotal, value) }
    func setLoud(_ value: Int) { node.environment.exclShown = value }
}

@Model struct ExclModificationsParent {
    var child = ExclModificationsModel()

    func onActivate() {
        node.forEach(observeModifications()) { _ in
            node.testResult.add("parent;")
        }
    }
}

@Suite(.modelTesting(exhaustivity: .off))
struct ModelExcludedModificationsTests {
    private func hits(_ result: TestResult, _ marker: String = "hit;") -> Int {
        result.value.components(separatedBy: marker).count - 1
    }

    @Test func excludedPropertiesDoNotFireObserveModifications() async throws {
        let result = TestResult()
        let model = ExclModificationsModel().withAnchor { $0.testResult = result }
        await settle()
        let before = hits(result)

        model.scroll = 1
        model.everything = 1
        await expect(model.everything == 1)
        #expect(hits(result) == before)

        model.content = 1
        try await waitUntil(hits(result) > before)
    }

    @Test func undoOnlyExclusionStillFiresObserveModifications() async throws {
        let result = TestResult()
        let model = ExclModificationsModel().withAnchor { $0.testResult = result }
        await settle()
        let before = hits(result)
        model.undoOnly = 1
        try await waitUntil(hits(result) > before)
    }

    @Test func excludedPropertyOnAChildDoesNotFireTheParent() async throws {
        let result = TestResult()
        let model = ExclModificationsParent().withAnchor { $0.testResult = result }
        await settle()
        let before = hits(result, "parent;")
        model.child.scroll = 1
        await expect(model.child.scroll == 1)
        #expect(hits(result, "parent;") == before)

        model.child.content = 1
        try await waitUntil(hits(result, "parent;") > before)
    }

    @Test func excludedStorageKeysDoNotFireObserveModifications() async throws {
        let result = TestResult()
        let model = ExclModificationsModel().withAnchor { $0.testResult = result }
        await settle()
        let before = hits(result)

        model.setEnvironment(1)
        model.setContribution(2)
        await expect(model.node.environment.exclQuiet == 1)
        #expect(hits(result) == before)

        model.setLoud(1)
        try await waitUntil(hits(result) > before)
    }
}
