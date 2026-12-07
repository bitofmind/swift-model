import Testing
import SwiftModel

// A write whose value equals the asserted baseline is not an unasserted modification.
// `@Model` writes to an `Equatable` property are already dropped by the observation side
// (`isSame`), but a non-`Equatable` property (here a dictionary of non-`Equatable` values)
// reports every write, so exhaustivity must compare the values itself.

private struct Opaque: Sendable {   // deliberately not Equatable
    var n: Int
}

@Model private struct EqualWriteModel {
    var other = 0
    var plain: [String: Int] = [:]          // Equatable
    var opaque: [String: Opaque] = [:]      // not Equatable: every write is reported
    var opaqueValue = Opaque(n: 0)          // not Equatable
    var child = EqualWriteChild()
    var children: [String: EqualWriteChild] = [:]   // not Equatable (model values)

    func assignEqualOpaque() { opaque = [:] }
    func roundTripOpaque() {
        opaque = ["a": Opaque(n: 1)]
        opaque = [:]
    }
    func changeOpaque() { opaque = ["a": Opaque(n: 1)] }
    func assignEqualPlain() { plain = [:] }
    func replaceChildSameValues() { child = EqualWriteChild() }
    func assignSameChildren() { children = [:] }
    func roundTripChildren() {
        children = ["a": EqualWriteChild()]
        children = [:]
    }
}

@Model private struct EqualWriteChild {
    var name = "x"
}

@Suite(.modelTesting)
struct ExhaustivityEqualWriteTests {
    // (a) a single write of an equal value, non-Equatable container
    @Test func equalWriteToNonEquatableDictionaryIsNotReported() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.assignEqualOpaque()
        model.other = 1
        await expect(model.other == 1)
    }

    // (a) Equatable property, already filtered by observation: stays quiet
    @Test func equalWriteToEquatableDictionaryIsNotReported() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.assignEqualPlain()
        model.other = 1
        await expect(model.other == 1)
    }

    // (a) model-valued (non-Equatable) dictionary
    @Test func equalWriteToModelValuedDictionaryIsNotReported() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.assignSameChildren()
        model.other = 1
        await expect(model.other == 1)
    }

    // (b) net-unchanged round trip: not reported without .transitions
    @Test func roundTripToOriginalValueIsNotReported() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.roundTripOpaque()
        model.roundTripChildren()
        model.other = 1
        await expect(model.other == 1)
    }

    // A genuine change is still reported.
    @Test func genuineChangeIsStillReported() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.changeOpaque()
        model.other = 1
        await withKnownIssue {
            await expect(model.other == 1)
        }
    }

    // (c) non-Equatable struct: equal by customDump
    @Test func equalWriteToNonEquatableValueIsNotReported() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.opaqueValue = Opaque(n: 0)
        model.other = 1
        await expect(model.other == 1)
    }

    @Test func differentNonEquatableValueIsReported() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.opaqueValue = Opaque(n: 2)
        model.other = 1
        await withKnownIssue {
            await expect(model.other == 1)
        }
    }

    // (d) replacing a child with a new instance of equal field values changes identity: reported.
    @Test func childReplacedWithSameValuesButNewIdentityIsReported() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.replaceChildSameValues()
        model.other = 1
        await withKnownIssue {
            await expect(model.other == 1)
        }
    }
}

@Suite(.modelTesting(exhaustivity: .adding(.transitions)))
struct ExhaustivityEqualWriteTransitionsTests {
    // With .transitions the sequence is asserted: a round trip is two transitions, and both
    // must be asserted in order (an unasserted one would fail at the end of the test).
    @Test func roundTripIsTwoTransitionsWithTransitions() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.roundTripOpaque()
        await expect { model.opaque.count == 1 }
        await expect { model.opaque.isEmpty }
    }

    // A write equal to the value it replaces is not a transition at all: the first
    // transition to assert is the real change, not the no-op before it.
    @Test func equalWriteIsNotATransition() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.assignEqualOpaque()
        model.changeOpaque()
        await expect { model.opaque.count == 1 }
    }

    // A trailing equal write is not a transition either (reported at the end of the test).
    @Test func trailingEqualWriteIsNotATransition() async {
        let model = EqualWriteModel().withAnchor()
        await settle()
        model.changeOpaque()
        await expect { model.opaque.count == 1 }
        model.opaque = model.opaque
    }
}
