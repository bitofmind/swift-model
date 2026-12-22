import Dependencies
import Foundation
import Synchronization
@_spi(ModelDriver) import SwiftModel

typealias Driver = ModelDriver<ModelTestClock>
extension Duration { var ns: Int64 { components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000 } }

/// EXPERIMENT: a backend and two clients, each its own process, stepped on one stopped clock.
///   AutomationExperiment [counted|arrival|busy] [seconds]
@main struct Main {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let args = CommandLine.arguments
        switch args.dropFirst().first {
        case "server": await server(mode: args[2])
        case "client": await client(name: args[2], port: UInt16(args[3])!, mode: args[4])
        case let mode: await Coordinator.run(mode: mode ?? "counted", seconds: args.count > 2 ? Int64(args[2])! : 30)
        }
    }

    static func server(mode: String) async {
        let clock = ModelTestClock(), driver = Driver(clock: clock)
        let peers = Mutex<[String: (Wire, DriverLink)]>([:])
        let send: @Sendable (String, String) -> Void = { name, line in
            guard let (wire, link) = peers.withLock({ $0[name] }) else { return }
            link.sent()
            wire.send(line)
        }
        let model = driver.anchor {
            Backend().withAnchor {
                $0.continuousClock = clock
                $0.link = ServerLink(
                    reply: { client, id, text in send(client, "reply|\(id)|\(text)") },
                    push: { text in for name in peers.withLock({ $0.keys.sorted() }) { send(name, "push|\(text)") } })
            }
        }
        let port = Wire.listen { wire in
            // The first line says who it is.
            let peer = Mutex<(name: String, link: DriverLink)?>(nil)
            wire.receive { parts in
                if parts[0] == "hello" {
                    let name = parts[1], link = driver.link(name)
                    peer.withLock { $0 = (name, link) }
                    link.arrived(mode) {
                        peers.withLock { $0[name] = (wire, link) }
                        model.connected.append(name)
                    }
                } else if let (name, link) = peer.withLock({ $0 }) {
                    link.arrived(mode) { model.post(client: name, id: parts[1], text: parts[2]) }
                }
            } closed: {
                guard let (name, link) = peer.withLock({ $0 }) else { return }
                link.closedByPeer {
                    peers.withLock { $0[name] = nil }
                    model.connected.removeAll { $0 == name }
                }
            }
        }
        await obey(driver, hello: "\(port)") { "stored \(model.stored) connected \(model.connected)" }
    }

    static func client(name: String, port: UInt16, mode: String) async {
        let clock = ModelTestClock(), driver = Driver(clock: clock)
        typealias Waiting = CheckedContinuation<String, any Error>
        struct Connection { var count = 0, wire: Wire?, link: DriverLink?, next = 0, waiting: [Int: Waiting] = [:] }
        let connection = Mutex(Connection())
        var api = ChatAPI(post: { text in
            try await withCheckedThrowingContinuation { (continuation: Waiting) in
                guard let (id, wire, link) = connection.withLock({ c -> (Int, Wire, DriverLink)? in
                    guard let wire = c.wire, let link = c.link else { return nil }
                    c.next += 1
                    c.waiting[c.next] = continuation
                    return (c.next, wire, link)
                }) else { return continuation.resume(throwing: Disconnected()) }
                link.sent()
                wire.send("post|\(id)|\(text)")
            }
        }, feed: {
            let (feed, pushed) = AsyncStream<String>.makeStream()
            let number = connection.withLock { $0.count += 1; return $0.count }
            let linkName = "\(name)-\(number)", link = driver.link(linkName), wire = Wire.connect(port: port)
            wire.receive { parts in
                link.arrived(mode) {
                    if parts[0] == "push" { pushed.yield(parts[1]) }
                    else { connection.withLock { $0.waiting.removeValue(forKey: Int(parts[1])!) }?.resume(returning: parts[2]) }
                }
            } closed: { link.closedByPeer() }
            connection.withLock { $0.wire = wire; $0.link = link }
            link.sent()
            wire.send("hello|\(linkName)")
            pushed.onTermination = { _ in
                link.close()
                wire.close()
                let waiting = connection.withLock { c in defer { c.wire = nil; c.link = nil; c.waiting = [:] }; return c.waiting }
                for (_, continuation) in waiting.sorted(by: { $0.key < $1.key }) { continuation.resume(throwing: Disconnected()) }
            }
            return feed
        })
        if mode == "busy" { api.post = driver.tracked("post", api.post) }
        let dependency = api
        let model = driver.anchor {
            Client(name: name, interval: name == "a" ? .seconds(1) : .milliseconds(700)).withAnchor {
                $0.continuousClock = clock
                $0.chat = dependency
            }
        }
        await obey(driver, hello: "ready") {
            "\(name): feed \(model.feed) answers \(model.answers) failures \(model.failures) saves \(model.saves)"
        }
    }

    /// Carries out the coordinator's commands, one line each.
    static func obey(_ driver: Driver, hello: String, state: @escaping @Sendable () -> String) async {
        let (lines, input) = AsyncStream<String>.makeStream()
        Thread.detachNewThread { while let line = readLine() { input.yield(line) }; exit(0) }
        say(hello)
        for await line in lines {
            if line == "state" { say(state()); continue }
            let command = try! JSONDecoder().decode(DriverCommand.self, from: Data(line.utf8))
            say(String(decoding: try! JSONEncoder().encode(await driver.perform(command)), as: UTF8.self))
        }
    }
    static func say(_ line: String) { print(line); fflush(stdout) }
}

extension DriverLink {
    /// "arrival" is the control: the model gets the message as soon as it arrives.
    func arrived(_ mode: String, _ handle: @escaping @Sendable () -> Void) {
        if mode == "arrival" { handle(); received {} } else { received(handle) }
    }
}

actor Child: DrivenProcess {
    private let process = Process(), input = Pipe(), output = Pipe()
    private var buffer = Data()
    init(_ arguments: [String]) {
        process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath!)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        try! process.run()
    }
    /// Blocks its thread for the answer; never suspends, so that questions don't mix.
    func hear() -> String {
        while true {
            if let end = buffer.firstIndex(of: 10) {
                defer { buffer = Data(buffer[(end + 1)...]) }
                return String(decoding: buffer[..<end], as: UTF8.self)
            }
            let more = output.fileHandleForReading.availableData
            precondition(!more.isEmpty, "a process ended")
            buffer += more
        }
    }
    func ask(_ line: String) -> String { input.fileHandleForWriting.write(Data((line + "\n").utf8)); return hear() }
    func perform(_ command: DriverCommand) throws -> DriverStatus {
        try JSONDecoder().decode(DriverStatus.self, from: Data(ask(String(decoding: JSONEncoder().encode(command), as: UTF8.self)).utf8))
    }
    nonisolated func stop() { process.terminate() }
}

enum Coordinator {
    static func run(mode: String, seconds: Int64) async {
        let started = ContinuousClock.now
        let server = Child(["server", mode]), port = await server.hear()
        var children = [server]
        for name in ["a", "b"] {
            let child = Child(["client", name, port, mode])
            _ = await child.hear()
            children.append(child)
        }
        let everyone = children, group = DrivenGroup(children), steps = Mutex(0)
        // A run that doesn't move is reported, with what it waits for.
        Task.detached {
            var last = -1
            while true {
                try? await Task.sleep(for: .seconds(8))
                let now = steps.withLock { $0 }
                if now == last { print("STUCK at \(group.now), waiting for \(group.waitingFor ?? "nothing")"); everyone.forEach { $0.stop() }; exit(2) }
                last = now
            }
        }
        func report() async {
            var states: [String] = []
            for child in everyone { states.append(await child.ask("state")) }
            print("\(group.now) | " + states.joined(separator: " | "))
        }
        try! await group.settle()
        await report()
        while try! await group.step(through: .seconds(seconds)) {
            steps.withLock { $0 += 1 }
            await report()
        }
        everyone.forEach { $0.stop() }
        FileHandle.standardError.write(Data("\(steps.withLock { $0 }) steps, \(ContinuousClock.now - started) real time\n".utf8))
    }
}
