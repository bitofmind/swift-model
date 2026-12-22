import ConcurrencyExtras

/// What a `DrivenGroup` asks of a process. Times are since the driver was made.
@available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
@_spi(ModelDriver) public enum DriverCommand: Codable, Sendable {
    case status
    /// Report when quiet, or after a moment if that takes long.
    case quiet
    /// Handle the first message held on a link.
    case deliver(link: Int)
    /// Move the time, and wake one sleeper if one is due.
    case wake(at: Duration)
}

@available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
@_spi(ModelDriver) public struct DriverStatus: Codable, Equatable, Sendable {
    public struct Link: Codable, Equatable, Sendable {
        public var id: Int, name: String, sent: Int, received: Int, isClosed: Bool, held: Int
    }
    public var isIdle: Bool
    /// The names of the work reported as busy.
    public var busy: [String]
    /// Sorted by name.
    public var links: [Link]
    public var nextSleep: Duration?
    public var lastActivityNs: UInt64
}

/// A process with a `ModelDriver`. For one elsewhere, send the command there, call the driver's
/// `perform`, and send back the status.
@available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
@_spi(ModelDriver) public protocol DrivenProcess: Sendable {
    func perform(_ command: DriverCommand) async throws -> DriverStatus
}

/// EXPERIMENT: steps one or more processes together, on clocks that stand still.
///
/// Processes affect each other only through messages, and those are held where they arrive
/// until everyone is quiet. Then each process handles one, in an order that doesn't depend on
/// which came first. So a run is the same every time, however long a message is on its way.
@available(macOS 13, iOS 16, tvOS 16, watchOS 9, *)
@_spi(ModelDriver) public final class DrivenGroup: Sendable {
    private let processes: [any DrivenProcess]
    private let state = LockIsolated<(now: Duration, waitingFor: String?)>((.zero, nil))

    public init(_ processes: [any DrivenProcess]) { self.processes = processes }

    /// The time of the last step, since the drivers were made.
    public var now: Duration { state.value.now }
    /// What `settle` waits for right now, to report when it takes too long.
    public var waitingFor: String? { state.value.waitingFor }

    /// Waits until every process is quiet and every message between them has been handled.
    /// It has no timeout: cancel the task to stop it.
    public func settle() async throws { _ = try await settled() }

    /// Moves to the next sleep in any process, no later than `limit`, and settles. `false` when none was due.
    @discardableResult
    public func step(through limit: Duration) async throws -> Bool {
        guard let next = try await settled().compactMap(\.nextSleep).min(), next <= limit else { return false }
        try await move(to: next)
        _ = try await settled()
        return true
    }

    /// Takes every step up to `time`, and ends there.
    public func advance(to time: Duration) async throws {
        while try await step(through: time) {}
        try await move(to: time)
    }

    /// Steps until `condition` is true, and stops at that moment. `false` if `limit` came first.
    public func advance(to limit: Duration, until condition: @Sendable () async throws -> Bool) async throws -> Bool {
        try await settle()
        while try await !condition() {
            guard try await step(through: limit) else {
                try await move(to: limit)
                return false
            }
        }
        return true
    }

    private func move(to time: Duration) async throws {
        state.withValue { $0.now = max($0.now, time) }
        _ = try await all(.wake(at: time))
    }

    private func settled() async throws -> [DriverStatus] {
        defer { state.withValue { $0.waitingFor = nil } }
        while true {
            try Task.checkCancellation()
            let first = try await all(.quiet)
            if let reason = Self.unsettled(first) {
                state.withValue { $0.waitingFor = reason }
                try await Task.sleep(for: .milliseconds(1))
                continue
            }
            // The reports are from different moments. If none has changed since, they were all
            // true at once, and nobody is left to start anything.
            guard try await all(.status) == first else { continue }
            if first.allSatisfy({ $0.links.allSatisfy { $0.held == 0 } }) { return first }
            _ = try await perform(first.map { status in
                status.links.first { $0.held > 0 }.map { .deliver(link: $0.id) } ?? .status
            })
        }
    }

    private static func unsettled(_ statuses: [DriverStatus]) -> String? {
        for (index, status) in statuses.enumerated() where !status.isIdle {
            return "process \(index): " + (status.busy.isEmpty ? "its model is working" : "busy with " + status.busy.joined(separator: ", "))
        }
        for (name, ends) in Dictionary(grouping: statuses.flatMap(\.links), by: \.name).sorted(by: { $0.key < $1.key }) {
            if ends.allSatisfy(\.isClosed) { continue }
            if ends.count != 2 { return "link \(name): it has \(ends.count) end(s), not 2" }
            if ends.contains(where: \.isClosed) { return "link \(name): only one end has closed" }
            if ends[0].sent != ends[1].received || ends[1].sent != ends[0].received { return "link \(name): a message on its way" }
        }
        return nil
    }

    private func all(_ command: DriverCommand) async throws -> [DriverStatus] {
        try await perform(processes.map { _ in command })
    }

    /// One command for each process, carried out at the same time.
    private func perform(_ commands: [DriverCommand]) async throws -> [DriverStatus] {
        try await withThrowingTaskGroup(of: (Int, DriverStatus).self) { group in
            for (index, (process, command)) in zip(processes, commands).enumerated() {
                group.addTask { (index, try await process.perform(command)) }
            }
            return try await group.reduce(into: [Int: DriverStatus]()) { $0[$1.0] = $1.1 }.sorted { $0.key < $1.key }.map(\.value)
        }
    }
}
