import Foundation
import Testing
@testable import SwiftModel

/// Regression suite for cross-@Model `Observed { ... }` propagation. Started as
/// a candidate reproducer for a gap reported by a downstream app on
/// Android (Swift 6.3 OSS toolchain, Android SDK) — but the bug was NOT
/// reproducible. Keeping the tests as a regression net.
///
/// **Empirical findings (2026-05-18)**:
/// - All 6 tests below PASS on macOS (both code paths).
/// - The same scenarios run as a standalone executable on the Android emulator
///   (via Swift 6.3 cross-compile + adb push + LD_LIBRARY_PATH) also PASS.
/// - Including the shape closest to the report:
///   `Observed { streams.map { $0.computedReadingChild } }` over
///   `IdentifiedArrayOf<Stream<C>>` (generic), with a computed property on
///   each Stream reading from its optional `Controller?` child @Model.
///
/// The reported "Observed fires only once on Android" was likely the
/// downstream effect of a separate app-side bug (the underlying media player
/// wasn't being prepared on Android, so streams weren't actually transitioning
/// state and the observation correctly didn't fire).
///
/// Field symptom: a stream model references a separate player-controller
/// @Model via an optional stored property
/// (`var playerController: Controller? = nil`). Reading
/// `playerController?.state` from an `Observed { ... }` closure does NOT
/// re-fire when `controller.state` changes — the observation appears to fire
/// only once at initial subscription. The team worked around this by mirroring
/// each consumed child property into a stored field on the parent
/// (`mirroredX`) via `node.onChange(of: controller.X) { _, v in mirroredX = v }`.
///
/// Each scenario runs with the observation registrar enabled (the default;
/// on non-Apple platforms `shouldEnableMainThreadObservation` is false, so
/// Android uses the background registrar) and with it disabled via
/// `.disableObservationRegistrar`. Internal observers track through
/// `AccessCollector` either way; the variants check that the registrar's write
/// notifications don't change what they see.
@Model fileprivate struct CrossObsParent {
    var child: CrossObsChild? = nil
    /// Snapshots collected from an `Observed { child?.x }` running on
    /// the parent's activation task.
    var snapshots: [Int?] = []

    func onActivate() {
        node.task {
            for await x in Observed(removeDuplicates: false, { child?.x }) {
                snapshots.append(x)
            }
        }
    }
}

@Model fileprivate struct CrossObsChild {
    var x: Int = 0
}

@Model fileprivate struct CrossObsParentDirect {
    var value: Int = 0
    var snapshots: [Int] = []
    func onActivate() {
        node.task {
            for await v in Observed(removeDuplicates: false, { value }) {
                snapshots.append(v)
            }
        }
    }
}

@Suite(.modelTesting(exhaustivity: .off)) struct CrossModelObservationTests {

    // MARK: - Registrar enabled (default)

    @Test func observedFiresForParentStoredProperty_registrar() async {
        let model = CrossObsParentDirect().withAnchor()
        model.value = 1
        model.value = 2
        model.value = 3
        await expect { model.snapshots.contains(3) }
    }

    @Test func observedFiresForChildStoredPropertyViaParent_registrar() async {
        let model = CrossObsParent().withAnchor()
        model.child = CrossObsChild()
        model.child?.x = 1
        model.child?.x = 2
        model.child?.x = 3
        await expect { model.snapshots.contains(3) }
    }

    @Test func observedFiresForGrandchildPropertyViaArrayMap_registrar() async {
        let model = CrossObsContainer(streams: [
            CrossObsStream(controller: CrossObsCtrl(value: 0)),
            CrossObsStream(controller: CrossObsCtrl(value: 0)),
        ]).withAnchor()
        model.streams[1].controller?.value = 7
        model.streams[1].controller?.value = 8
        model.streams[1].controller?.value = 9
        await expect { model.snapshots.contains(where: { $0.contains(9) }) }
    }

    // MARK: - AccessCollector path (forced via .disableObservationRegistrar)

    @Test func observedFiresForParentStoredProperty_accessCollector() async {
        let model = withModelOptions([.disableObservationRegistrar]) {
            CrossObsParentDirect().withAnchor()
        }
        model.value = 1
        model.value = 2
        model.value = 3
        await expect { model.snapshots.contains(3) }
    }

    @Test func observedFiresForChildStoredPropertyViaParent_accessCollector() async {
        let model = withModelOptions([.disableObservationRegistrar]) {
            CrossObsParent().withAnchor()
        }
        model.child = CrossObsChild()
        model.child?.x = 1
        model.child?.x = 2
        model.child?.x = 3
        await expect { model.snapshots.contains(3) }
    }

    @Test func observedFiresForGrandchildPropertyViaArrayMap_accessCollector() async {
        let model = withModelOptions([.disableObservationRegistrar]) {
            CrossObsContainer(streams: [
                CrossObsStream(controller: CrossObsCtrl(value: 0)),
                CrossObsStream(controller: CrossObsCtrl(value: 0)),
            ]).withAnchor()
        }
        model.streams[1].controller?.value = 7
        model.streams[1].controller?.value = 8
        model.streams[1].controller?.value = 9
        await expect { model.snapshots.contains(where: { $0.contains(9) }) }
    }
}

@Model fileprivate struct CrossObsContainer {
    var streams: [CrossObsStream] = []
    var snapshots: [[Int]] = []
    func onActivate() {
        node.task {
            for await values in Observed(removeDuplicates: false, {
                streams.map { $0.controller?.value ?? -1 }
            }) {
                snapshots.append(values)
            }
        }
    }
}

@Model fileprivate struct CrossObsStream: Identifiable {
    let id = UUID()
    var controller: CrossObsCtrl? = nil
}

@Model fileprivate struct CrossObsCtrl: Identifiable {
    let id = UUID()
    var value: Int = 0
}
