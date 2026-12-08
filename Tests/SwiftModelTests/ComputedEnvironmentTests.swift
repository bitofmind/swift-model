import Testing
import Observation
@testable import SwiftModel

extension EnvironmentKeys {
    var cwWidthPerTime: ComputedEnvironment<Double> { .init(defaultValue: 1) }
    var cwFieldDuration: ComputedEnvironment<Double> { .init(defaultValue: 0) }
    var cwSecret: ComputedEnvironment<String> { .init(defaultValue: "none") }
    var cwHoveredRow: ComputedEnvironment<Int?> { .init(defaultValue: nil) }
}

/// A memoized provider is a dedup firewall: readers depend on the memoized value, so a source
/// change that leaves the value the same notifies none of them.
@Model private struct CWHoverEditor {
    var hoverY = 0.0
    @Provides(\.cwHoveredRow) @Memoized var hoveredRow: Int? { hoverY < 0 ? nil : Int(hoverY / 10) }
    var rows: [CWItem] = [CWItem()]
}

@Model private struct CWItem {
    var start = 2.0
    var x: Double { start * node.environment.cwWidthPerTime }
    var duration: Double { node.environment.cwFieldDuration }
    var secret: String { node.environment.cwSecret }
}

@Model private struct CWTrack {
    var items: [CWItem] = [CWItem()]
    var isMagnified = false
    @Provides(\.cwWidthPerTime) var widthPerTime: Double { isMagnified ? 100 : 10 }
}

@Model private struct CWEditor {
    @Provides(\.cwWidthPerTime) var widthPerTime = 10.0
    var fieldStart = 0.0
    var fieldEnd = 5.0
    @Provides(\.cwFieldDuration) var fieldDuration: Double { fieldEnd - fieldStart }
    @Provides(\.cwSecret) private var secret = "editor"
    var items: [CWItem] = [CWItem()]
    var tracks: [CWTrack] = []

    func setSecret(_ value: String) { secret = value }
}

/// A child that records every value of the environment its observer sees, to check that
/// observation follows the providing property.
@Model private struct CWObserver {
    var seen: [Double] = []

    func onActivate() {
        node.forEach(Observed { node.environment.cwWidthPerTime }) { value in
            seen.append(value)
        }
    }
}

@Model private struct CWObservedEditor {
    @Provides(\.cwWidthPerTime) var widthPerTime = 10.0
    var observer = CWObserver()
}

@Suite(.modelTesting)
struct ComputedEnvironmentTests {
    @Test func descendantReadsTheProvidedValue() async {
        let editor = CWEditor().withAnchor()
        await expect {
            editor.items[0].x == 20
            editor.items[0].duration == 5
        }
    }

    @Test func readFollowsTheSourceWithoutLag() async {
        let editor = CWEditor().withAnchor()
        editor.widthPerTime = 20
        // Deliberately synchronous: there is no copy to wait for, so the very next read sees it.
        #expect(editor.items[0].node.environment.cwWidthPerTime == 20)
        await expect {
            editor.widthPerTime == 20
            editor.items[0].x == 40
        }
    }

    @Test func computedProviderFollowsItsInputs() async {
        let editor = CWEditor().withAnchor()
        editor.fieldEnd = 8
        await expect {
            editor.fieldEnd == 8
            editor.items[0].duration == 8
        }
    }

    @Test func privatePropertyCanProvide() async {
        let editor = CWEditor().withAnchor()
        await expect(editor.items[0].secret == "editor")
        editor.setSecret("changed")
        await expect(editor.items[0].secret == "changed")
    }

    @Test func defaultValueWithoutProvider() async {
        let item = CWItem().withAnchor()
        await expect {
            item.x == 2
            item.secret == "none"
        }
    }

    @Test func nearestProviderWins() async {
        let editor = CWEditor(tracks: [CWTrack()]).withAnchor()
        editor.widthPerTime = 7
        editor.tracks[0].isMagnified = true
        await expect {
            editor.widthPerTime == 7
            editor.tracks[0].isMagnified == true
            editor.items[0].x == 14       // the editor's value
            editor.tracks[0].items[0].x == 200  // the track's own provider
        }
    }

    @Test func modelCanReadWhatItProvides() async {
        let editor = CWEditor().withAnchor()
        await expect(editor.node.environment.cwWidthPerTime == 10)
    }

    @Test(arguments: [ModelOption(), .disableObservationRegistrar])
    func observersFollowTheProvidingProperty(options: ModelOption) async {
        let editor = CWObservedEditor().withAnchor(options: options)
        await settle()
        editor.widthPerTime = 30
        await expect {
            editor.widthPerTime == 30
            editor.observer.seen == [10, 30]
        }
    }
}

@Suite(.modelTesting(exhaustivity: .off))
struct ComputedEnvironmentObservationTests {
    @Test func observationRegistrarTracksTheSource() async {
        let editor = CWEditor().withAnchor()
        let item = editor.items[0]
        let changed = LockedValue(false)
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            withObservationTracking {
                _ = item.x
            } onChange: {
                changed.setValue(true)
            }
            editor.widthPerTime = 11
            #expect(changed.value)
        }
    }

    @Test func memoizedProviderOnlyNotifiesOnChange() async {
        let editor = CWHoverEditor().withAnchor()
        let row = editor.rows[0]
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            // Warm the memoize first. A memoize's first evaluation sets up its tracking with a
            // nested withObservationTracking, whose accesses Observation merges into an
            // enclosing one, so a cold read inside an observer also registers the memoize's
            // inputs, once. That is memoize behaviour, independent of the environment.
            _ = row.node.environment.cwHoveredRow
            let changed = LockedValue(false)
            withObservationTracking {
                _ = row.node.environment.cwHoveredRow
            } onChange: {
                changed.setValue(true)
            }
            editor.hoverY = 3   // still row 0: the reader is not notified
            editor.hoverY = 7
            await settle()      // the memoize re-evaluates asynchronously
            #expect(!changed.value)
            editor.hoverY = 12  // row 1
            await settle()
            #expect(changed.value)
        }
    }

    @Test func noObservationWhenAnUnrelatedPropertyChanges() async {
        let editor = CWEditor().withAnchor()
        let item = editor.items[0]
        let changed = LockedValue(false)
        if #available(macOS 14.0, iOS 17.0, watchOS 10.0, tvOS 17.0, *) {
            withObservationTracking {
                _ = item.node.environment.cwWidthPerTime
            } onChange: {
                changed.setValue(true)
            }
            editor.fieldStart = 1
            #expect(!changed.value)
        }
    }
}

