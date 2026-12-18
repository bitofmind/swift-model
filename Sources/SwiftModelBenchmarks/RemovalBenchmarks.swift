import SwiftModel
import Foundation

// MARK: - 14. Bulk removal

/// Removing many models at once, and the release of their last-seen state afterwards.
/// Outside tests a removed model reads its last state for 2 s, then its state is reset to
/// the one it was anchored with.
func benchBulkRemoval() {
    printHeader("14. Bulk removal")
    for rows in [1_250, 2_500, 5_000, 10_000] {
    var best = UInt64.max
    for _ in 0..<5 {
        let (root, anchor) = BenchKeyRoot(rows: (0..<rows).map { BenchKeyRow(id: $0) }).returningAnchor()
        let start = DispatchTime.now().uptimeNanoseconds
        root.rows = []
        best = min(best, DispatchTime.now().uptimeNanoseconds - start)
        withExtendedLifetime(anchor) {}
    }
    print("  remove \(rows) rows in one write (best of 5)       \(best / 1_000_000) ms")
    }

    // The release itself: a removed row reads its last value until it runs.
    let (root, anchor) = BenchKeyRoot(rows: [BenchKeyRow(id: 0, value: 7)]).returningAnchor()
    let removed = root.rows[0]
    removed.value = 9
    root.rows = []
    let before = removed.value
    Thread.sleep(forTimeInterval: 2.5)
    let after = removed.value
    print("  removed row reads \(before) at once, \(after) after 2.5 s (expect 9, then the anchored 7)")
    withExtendedLifetime(anchor) {}
}
