import Testing
@testable import SwiftModel
#if canImport(SwiftUI)
import SwiftUI

/// Bindings to child models from `@ObservedModel`. Until 1.11 a write through `$model.child`
/// was silently dropped for a non-optional child (optional children and arrays already wrote).
@Suite(.modelTesting(exhaustivity: .off))
struct ModelBindingTests {
    @MainActor @Test func writingADifferentChildReplacesIt() async {
        let parent = BindingParent().withAnchor()
        let observed = ObservedModel(wrappedValue: parent)

        observed.child.wrappedValue = BindingChild(value: 7)
        await expect(parent.child.value == 7)
    }

    @MainActor @Test func writingTheSameChildIsNoChange() async {
        let parent = BindingParent().withAnchor()
        let observed = ObservedModel(wrappedValue: parent)
        let original = parent.child

        observed.child.wrappedValue = original
        #expect(parent.child.id == original.id)
    }

    @MainActor @Test func derivedBindingsWriteTheChildsProperties() async {
        let parent = BindingParent().withAnchor()
        let observed = ObservedModel(wrappedValue: parent)
        let original = parent.child

        observed.child.value.wrappedValue = 3
        await expect(parent.child.value == 3)
        #expect(parent.child.id == original.id)

        observed.binding.child.value.wrappedValue = 4
        await expect(parent.child.value == 4)
        #expect(parent.child.id == original.id)
    }

    @MainActor @Test func nestedModelBindingReplacesTheGrandchild() async {
        let parent = BindingParent().withAnchor()
        let observed = ObservedModel(wrappedValue: parent)

        observed.binding.child.wrappedValue = BindingChild(value: 9)
        await expect(parent.child.value == 9)
    }

    @MainActor @Test func readOnlyChildBindingStillDerives() async {
        let parent = BindingParent().withAnchor()
        let observed = ObservedModel(wrappedValue: parent)

        observed.computedChild.value.wrappedValue = 5
        await expect(parent.child.value == 5)
    }
}

@Model private struct BindingChild {
    var value = 0
}

@Model private struct BindingParent {
    var child = BindingChild()
    var computedChild: BindingChild { child }
}
#endif
