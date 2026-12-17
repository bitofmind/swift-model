import Testing
@testable import SwiftModel

@Model private struct MAWRoot {
    var value = 0
    var items: [MAWItem] = []
    func add() -> MAWItem {
        let item = MAWItem()
        items.append(item)
        return item
    }
}

@Model private struct MAWItem {
    var root: MAWRoot {
        node.memoize(for: "root") { node.mapHierarchy(for: .ancestors) { $0 as? MAWRoot }.first! }
    }
    func bump() { root.value = 7 }
}

@Suite(.modelTesting)
struct MemoizedAncestorWriteTests {
    @Test(arguments: UpdatePath.allCases)
    func writeThroughMemoizedAncestorReachesTester(updatePath: UpdatePath) async {
        let root = updatePath.withOptions { MAWRoot().withAnchor() }
        let item = root.add()
        await settle()
        item.bump()
        await expect(root.value == 7)
    }
}
