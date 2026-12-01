import Testing

// SwiftModelMacros is a host-only macro target; see ModelRefMacroTests.
#if canImport(SwiftModelMacros)
import SwiftSyntaxMacros
import SwiftSyntaxMacrosTestSupport
import SwiftModelMacros
import MacroTesting

@Suite(.macros(["Memoized": MemoizedMacro.self], record: .never))
struct MemoizedMacroTests {
    @Test func onProperty() {
        assertMacro {
            """
            struct List {
                @Memoized var sorted: [Int] {
                    items.sorted()
                }
            }
            """
        } expansion: {
            #"""
            struct List {
                var sorted: [Int] {
                    return node.memoize(for: SwiftModel._MemoizedKey("sorted")) {
                        items.sorted()
                    }
                }
            }
            """#
        }
    }

    @Test func onGetter() {
        assertMacro {
            """
            struct List {
                var sorted: [Int] {
                    @Memoized get {
                        let copy = items
                        return copy.sorted()
                    }
                }
            }
            """
        } expansion: {
            #"""
            struct List {
                var sorted: [Int] {
                    get {
                        return node.memoize(for: SwiftModel._MemoizedKey("sorted")) {
                            let copy = items
                            return copy.sorted()
                        }
                    }
                }
            }
            """#
        }
    }

    @Test func withDebugOptions() {
        assertMacro {
            """
            struct List {
                @Memoized(debug: .triggers(.withValue)) var sorted: [Int] {
                    items.sorted()
                }
            }
            """
        } expansion: {
            #"""
            struct List {
                var sorted: [Int] {
                    return node.memoize(for: SwiftModel._MemoizedKey("sorted"), debug: .triggers(.withValue)) {
                        items.sorted()
                    }
                }
            }
            """#
        }
    }

    @Test func withCustomKey() {
        assertMacro {
            """
            struct List {
                @Memoized(key: "sortedItems", debug: .triggers()) var sorted: [Int] {
                    items.sorted()
                }
            }
            """
        } expansion: {
            """
            struct List {
                var sorted: [Int] {
                    return node.memoize(for: "sortedItems", debug: .triggers()) {
                        items.sorted()
                    }
                }
            }
            """
        }
    }

    @Test func onThrowingGetterIsAnError() {
        assertMacro {
            """
            struct List {
                var sorted: [Int] {
                    @Memoized get throws { items.sorted() }
                }
            }
            """
        } diagnostics: {
            """
            struct List {
                var sorted: [Int] {
                    @Memoized get throws { items.sorted() }
                    ┬────────
                    ╰─ 🛑 @Memoized getters can't be 'async' or 'throws'
                }
            }
            """
        }
    }
}
#endif
