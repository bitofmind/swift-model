import SwiftModel
import Foundation

// MARK: - 13. Unobserved synthetic-path reads

/// Environment / preference / `isAlive` reads at the leaf of a 5-level tree with nothing
/// observing (no SwiftUI, no TestAccess, no `Observed`). The access-hook key paths
/// (`[environmentKey:]`, `[_metadata:]`, `[parentsOf:]`, ...) are generic key paths with
/// subscript arguments, instantiated through `_swift_getKeyPath`; they must not be built
/// when nothing consumes them.
func benchUnobservedSyntheticReads() {
    printHeader("13. Unobserved synthetic-path reads (5-level tree)")
    let (root, anchor) = BenchChain().buildDown(4).returningAnchor()
    var leaf = root
    while let c = leaf.child { leaf = c }
    measure("environment read at leaf (walks 5 contexts)", iterations: 100_000) {
        blackhole &+= leaf.env
    }
    measure("preference read at root (aggregates 5 contexts)", iterations: 100_000) {
        blackhole &+= root.pref
    }
    measure("node.isAlive at leaf", iterations: 200_000) {
        blackhole &+= leaf.alive ? 1 : 0
    }
    withExtendedLifetime(anchor) {}
}
