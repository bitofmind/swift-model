@_spi(ModelDriver) import SwiftModel
import SwiftUI

@main
struct StandupsApp: App {
    @State private var model: AppFeature

    init() {
        #if DEBUG && os(macOS)
        if #available(macOS 15, *), let output = ProcessInfo.processInfo.environment["STANDUPS_AUTOMATION"] {
            _model = State(initialValue: Automation.start(output: URL(fileURLWithPath: output)))
            return
        }
        #endif
        _model = State(initialValue: AppFeature(path: []).withDebug().withAnchor())
    }

    var body: some Scene {
        WindowGroup {
            AppView(model: model)
        }
    }
}

#if DEBUG && os(macOS)
import AppKit
import ConcurrencyExtras
import Speech

/// EXPERIMENT: the running app, driven through a whole meeting on a clock that stands still.
@available(macOS 15, *)
@MainActor enum Automation {
    static func start(output: URL) -> AppFeature {
        let clock = ModelTestClock()
        let driver = ModelDriver(clock: clock)
        let saves = LockIsolated<[ModelTestClock.Instant]>([])
        let model = driver.anchor {
            AppFeature(path: []).withAnchor {
                $0.continuousClock = clock
                $0.dataManager = DataManager(
                    load: { _ in try JSONEncoder().encode([Standup.mock]) },
                    save: { _, _ in saves.withValue { $0.append(clock.now) } }
                )
                // One word every half second, on the model's clock.
                $0.speechClient = SpeechClient(
                    authorizationStatus: { .authorized },
                    requestAuthorization: { .authorized },
                    startTask: { _ in
                        AsyncThrowingStream { continuation in
                            Task {
                                for word in 1... {
                                    try await clock.sleep(for: .milliseconds(500))
                                    continuation.yield(.init(bestTranscription: .init(formattedString: "word \(word)"), isFinal: false))
                                }
                            }
                        }
                    }
                )
            }
        }
        Task { await run(driver, model, saves, output) }
        return model
    }

    static func run(_ driver: ModelDriver<ModelTestClock>, _ model: AppFeature, _ saves: LockIsolated<[ModelTestClock.Instant]>, _ output: URL) async {
        var lines: [String] = []
        func log(_ text: String) { lines.append(text); print(text) }
        while NSApp?.windows.contains(where: { $0.isVisible }) != true { try? await Task.sleep(for: .milliseconds(20)) }
        let began = ContinuousClock.now
        let end = ModelTestClock.Instant(offset: .seconds(600))
        var meeting: RecordMeeting? { model.path.compactMap { if case let .record(meeting) = $0 { meeting } else { nil } }.last }

        try! await driver.settle()
        let detail = model.standupsList.standupDetails[0]
        let meetingsBefore = detail.standup.meetings.count
        model.path.append(.detail(detail.id))
        detail.startMeetingButtonTapped()
        try! await driver.settle()
        log("meeting screen: \(meeting != nil)")
        capture("0-start", output)

        // Every step: the clock stands still, so this is what the app shows at that instant.
        var steps = 0
        while meeting != nil, (try! await driver.step(through: end)) {
            try! await driver.settle()
            steps += 1
            if let meeting {
                log("\(driver.clock.now.offset): elapsed \(meeting.secondsElapsed), speaker \(meeting.speakerIndex), \(meeting.transcript)")
                if driver.clock.now.offset == .seconds(25) { capture("1-at-25", output) }
            }
        }
        log("meeting over at \(driver.clock.now.offset) after \(steps) steps; meetings saved in model: \(detail.standup.meetings.count - meetingsBefore)")
        capture("2-end", output)
        let before = saves.value
        log("written to disk so far, at: \(before.map(\.offset))")
        let saved = try! await driver.advance(to: end) { saves.value.count > before.count }
        log("written to disk: \(saved) at \(driver.clock.now.offset)")
        log("real time: \(ContinuousClock.now - began)")
        try? lines.joined(separator: "\n").write(to: output.appending(path: "log.txt"), atomically: true, encoding: .utf8)
        exit(0)
    }

    static func capture(_ name: String, _ output: URL) {
        guard let view = NSApp.windows.first(where: { $0.isVisible })?.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: output.appending(path: "\(name).png"))
    }
}
#endif
