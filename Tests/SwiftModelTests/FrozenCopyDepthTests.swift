import Testing
@testable import SwiftModel

// Regression tests for a shallow `frozenCopy`. The transform visitor freezes a parent
// before its children and then writes each frozen child back into the parent, which by
// then is itself a frozen copy. A frozen copy's setters drop writes unless a snapshot is
// being applied, so every write-back was silently lost: only the root got a new
// `Reference`, and every child kept the source's.
//
// That broke `TestAccess.checkExhaustion`, which deep-copies `lastState` under its lock
// so the diff can walk it outside the lock. `didModify` mutates `lastState`'s frozen
// children in place, so the diff walked nodes another thread was writing, through the
// unlocked snapshot read. Reported stack (a downstream app's editor tests, SIGBUS/SIGSEGV):
//   swift_retain ← initializeWithCopy (<Model>._State) ← _ModelSourceBox._directRead
//   ← customMirror ← isMirrorEqual ← diffMessage ← TestAccess.checkExhaustion
//
// The race itself is a few instructions wide and needs a freed field to be reused before
// the stale retain, so these tests check the structural cause deterministically instead.
struct FrozenCopyDepthTests {
    @Test func frozenCopyRebuildsEveryNode() {
        let live = DepthParent().withAnchor()
        let frozen = frozenCopy(live)
        let refrozen = frozenCopy(frozen)

        for (source, copy) in [(live, frozen), (frozen, refrozen)] {
            #expect(ref(source) != ref(copy))
            #expect(ref(source.child) != ref(copy.child))
            #expect(ref(source.child.grandchild) != ref(copy.child.grandchild))
            #expect(ref(source.items[0]) != ref(copy.items[0]))
            #expect(ref(source.optional!) != ref(copy.optional!))
        }
        #expect(frozen.child.lifetime == .frozenCopy)
        #expect(frozen.child.grandchild.lifetime == .frozenCopy)
        #expect(frozen.items[1].lifetime == .frozenCopy)
        #expect(frozen.optional?.lifetime == .frozenCopy)
    }

    // The `checkExhaustion` shape: copy a `lastState`-like tree, then mutate the tree's
    // frozen child in place the way `didModify` does. The copy must not see the write.
    @Test func inPlaceWriteToSourceDoesNotReachCopy() {
        let tree = DepthParent().withAnchor().mirrorCopy
        let copy = frozenCopy(tree)

        // `didModify` writes `lastState` through `_writeToFrozenState`, not the setter chain.
        tree.child.modelContext._source._writeToFrozenState(\DepthChild._ModelState.value, 1)
        tree.child.grandchild.modelContext._source._writeToFrozenState(\DepthGrandchild._ModelState.value, 2)
        tree.items[0].modelContext._source._writeToFrozenState(\DepthChild._ModelState.value, 3)

        #expect(tree.child.value == 1)
        #expect(tree.child.grandchild.value == 2)
        #expect(tree.items[0].value == 3)
        #expect(copy.child.value == 0)
        #expect(copy.child.grandchild.value == 0)
        #expect(copy.items[0].value == 0)
    }

    // The shallow copy also wrote INTO a pre-anchor source. Its write-back into the frozen
    // root was dropped, so the visitor then descended through the source's own child and
    // stored each frozen grandchild in that child's pre-anchor state. `TestAccess` copies the
    // root before anchoring it, so a model shared by two parents was anchored as two
    // separate models under `.modelTesting` (production anchoring was unaffected).
    @Test func copyOfPreAnchorModelLeavesSourceUntouched() {
        let editor = SharingEditor()
        _ = frozenCopy(editor)
        #expect(editor.show.pool.lifetime != .frozenCopy)
        #expect(ref(editor.show.pool) == ref(editor.pool))
    }

    @Test(.modelTesting(exhaustivity: .off)) func sharedChildStaysSharedUnderTestAnchor() async {
        let editor = SharingEditor().withAnchor()
        editor.show.pool.items = [1, 2]
        #expect(editor.pool.items == [1, 2])
    }

    // A frozen copy is immutable once built. Only `TestAccess`'s mirror of the last state
    // (`mirrorCopy`) is updated in place, and it is never handed out.
    @Test func aBuiltFrozenCopyRejectsSnapshotWrites() {
        let frozen = frozenCopy(DepthParent().withAnchor())

        // SwiftModel's own write path (`isApplyingSnapshot`) no longer reaches it…
        threadLocals.withValue(true, at: \.isApplyingSnapshot) {
            frozen.child.value = 1
            frozen.child.modelContext._source._modelState.value = 1
        }
        // …nor does the mirror's.
        withKnownIssue {
            frozen.child.grandchild.modelContext._source._writeToFrozenState(\DepthGrandchild._ModelState.value, 2)
        } matching: { issue in
            issue.description.contains("Writing to a frozen copy of `DepthGrandchild` that isn't a test mirror")
        }
        #expect(frozen.child.value == 0)
        #expect(frozen.child.grandchild.value == 0)
    }

    // A frozen copy of a mirror is immutable too, so `checkExhaustion`'s copy of the last
    // state and the values `TestAccess` records can't change under a reader.
    @Test func aFrozenCopyOfTheMirrorIsImmutable() {
        let mirror = DepthParent().withAnchor().mirrorCopy
        let copy = frozenCopy(mirror)
        withKnownIssue {
            copy.child.modelContext._source._writeToFrozenState(\DepthChild._ModelState.value, 1)
        } matching: { issue in
            issue.description.contains("isn't a test mirror")
        }
        #expect(copy.child.value == 0)
    }

    // Writing through a frozen copy from user code is reported as before, and has no effect.
    @Test func aUserWriteToAFrozenCopyIsReported() {
        let frozen = frozenCopy(DepthParent().withAnchor())
        withKnownIssue {
            frozen.child.value = 1
        } matching: { issue in
            issue.description.contains("Modifying a frozen copy of `DepthChild`")
        }
        #expect(frozen.child.value == 0)
    }

    private func ref<M: Model>(_ model: M) -> ObjectIdentifier {
        ObjectIdentifier(model.modelContext._source.reference)
    }
}

@Model private struct DepthParent {
    var child = DepthChild()
    var items: [DepthChild] = [DepthChild(), DepthChild()]
    var optional: DepthChild? = DepthChild()
}

@Model private struct DepthChild {
    var value = 0
    var grandchild = DepthGrandchild()
}

@Model private struct DepthGrandchild {
    var value = 0
}

/// One pool held twice: directly and through `show`, as an editor shares its stream pool
/// with the show model it drives.
@Model private struct SharingEditor {
    var pool = SharedPool()
    var show: SharingShow
    init() {
        show = SharingShow(pool: pool)
    }
}

@Model private struct SharingShow {
    @ModelRef var pool: SharedPool
}

@Model private struct SharedPool {
    var items: [Int] = []
}
