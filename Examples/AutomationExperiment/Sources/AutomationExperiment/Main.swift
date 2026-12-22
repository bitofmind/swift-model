import Dependencies
import Foundation
import Synchronization
@_spi(ModelDriver) import SwiftModel

typealias Driver = ModelDriver<ModelTestClock>
extension Duration { var ns: Int64 { components.seconds * 1_000_000_000 + components.attoseconds / 1_000_000_000 } }

/// EXPERIMENT: a backend and two clients, each its own process, stepped on one stopped clock.
///   AutomationExperiment [counted|uncounted|busy] [seconds]
@main struct Main {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)
        let args = CommandLine.arguments
        switch args.dropFirst().first {
        case "server": await server()
        case "client": await client(name: args[2], port: UInt16(args[3])!, mode: args[4])
        case let mode: await Coordinator.run(mode: mode ?? "counted", seconds: args.count > 2 ? Int64(args[2])! : 30)
        }
    }

    static func server() async {
        let clock = ModelTestClock(), driver = Driver(clock: clock)
        let wires = Mutex<[Wire]>([])
        let model = driver.anchor {
            Backend().withAnchor {
                $0.continuousClock = clock
                $0.link = ServerLink(
                    reply: { client, id, text in driver.messageSent(); wires.withLock { $0[client] }.send("reply|\(id)|\(text)") },
                    push: { text in for wire in wires.withLock({ $0 }) { driver.messageSent(); wire.send("push|\(text)") } })
            }
        }
        let port = Wire.listen { wire in
            let index = wires.withLock { $0.append(wire); return $0.count - 1 }
            wire.receive { parts in
                model.post(client: index, id: parts[1], text: parts[2])
                driver.messageReceived()
            }
        }
        await obey(driver, hello: "\(port)") { "stored \(model.stored.count)" }
    }

    static func client(name: String, port: UInt16, mode: String) async {
        let clock = ModelTestClock(), driver = Driver(clock: clock)
        let wire = Wire.connect(port: port)
        let waiting = Mutex<(next: Int, [String: CheckedContinuation<String, any Error>])>((0, [:]))
        let (feed, pushed) = AsyncStream<String>.makeStream()
        wire.receive { parts in
            if parts[0] == "push" { pushed.yield(parts[1]) }
            else { waiting.withLock { $0.1.removeValue(forKey: parts[1]) }?.resume(returning: parts[2]) }
            driver.messageReceived()
        }
        var api = ChatAPI(post: { text in
            try await withCheckedThrowingContinuation { continuation in
                let id = waiting.withLock { $0.next += 1; $0.1["\($0.next)"] = continuation; return $0.next }
                driver.messageSent()
                wire.send("post|\(id)|\(text)")
            }
        }, feed: { feed })
        if mode == "busy" { api.post = driver.tracked(api.post) }
        let dependency = api
        let model = driver.anchor {
            Client(name: name, interval: name == "a" ? .seconds(1) : .milliseconds(700)).withAnchor {
                $0.continuousClock = clock
                $0.chat = dependency
            }
        }
        await obey(driver, hello: "ready") {
            "\(name): feed \(model.feed.count) last \(model.feed.last ?? "-") answers \(model.answers) timeouts \(model.timeouts) saves \(model.saves)"
        }
    }

    /// Carries out the coordinator's commands, one line each.
    static func obey(_ driver: Driver, hello: String, state: @escaping @Sendable () -> String) async {
        let (lines, input) = AsyncStream<String>.makeStream()
        Thread.detachNewThread { while let line = readLine() { input.yield(line) }; exit(0) }
        say(hello)
        for await line in lines {
            let parts = line.split(separator: " ")
            let at = parts.count > 1 ? ModelTestClock.Instant(offset: .nanoseconds(Int64(parts[1])!)) : .init()
            switch parts[0] {
            case "quiet": await driver.quiet(); say(report(driver))
            case "status": say(report(driver))
            case "move": driver.clock.moveTime(to: at); say("ok")
            case "wake": _ = driver.clock.wakeNext(through: at); say("ok")
            default: say(state())
            }
        }
    }
    static func report(_ driver: Driver) -> String {
        let s = driver.status
        return "\(s.isIdle ? 1 : 0) \(s.sent) \(s.received) \(s.lastActivityNs) \(driver.clock.nextDeadline?.offset.ns ?? -1)"
    }
    static func say(_ line: String) { print(line); fflush(stdout) }
}

final class Child: @unchecked Sendable {
    private let process = Process(), input = Pipe(), output = Pipe()
    private var lines: AsyncLineSequence<FileHandle.AsyncBytes>.AsyncIterator
    init(_ arguments: [String]) {
        process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath!)
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        lines = output.fileHandleForReading.bytes.lines.makeAsyncIterator()
        try! process.run()
    }
    func hear() async -> String { try! await lines.next()! }
    func ask(_ command: String) async -> String { input.fileHandleForWriting.write(Data((command + "\n").utf8)); return await hear() }
    func stop() { process.terminate() }
}

struct Report: Equatable {
    var idle: Bool, sent: Int, received: Int, activity: UInt64, next: Int64?
    init(_ line: String) {
        let p = line.split(separator: " ")
        idle = p[0] == "1"; sent = Int(p[1])!; received = Int(p[2])!; activity = UInt64(p[3])!
        next = p[4] == "-1" ? nil : Int64(p[4])!
    }
}

enum Coordinator {
    static func all(_ children: [Child], _ command: String) async -> [String] {
        await withTaskGroup(of: (Int, String).self) { group in
            for (i, child) in children.enumerated() { group.addTask { (i, await child.ask(command)) } }
            var result = [String](repeating: "", count: children.count)
            for await (i, line) in group { result[i] = line }
            return result
        }
    }

    /// Everyone is quiet, no message is on its way, and a second look finds nothing changed.
    static func settle(_ children: [Child], counted: Bool) async -> [Report] {
        while true {
            let first = await all(children, "quiet").map(Report.init)
            if !counted { return first }
            guard first.reduce(0, { $0 + $1.sent - $1.received }) == 0 else { try? await Task.sleep(for: .milliseconds(2)); continue }
            if await all(children, "status").map(Report.init) == first { return first }
        }
    }

    static func run(mode: String, seconds: Int64) async {
        let started = ContinuousClock.now
        let server = Child(["server"]), port = await server.hear()
        var children = [server]
        for name in ["a", "b"] {
            // One at a time, so that the server knows them by the same number every run.
            let child = Child(["client", name, port, mode])
            _ = await child.hear()
            children.append(child)
        }
        let everyone = children, position = Mutex<Int64>(0)
        // A run that can't move is reported, with where it stood.
        Task {
            var last: Int64 = -1
            while true {
                try? await Task.sleep(for: .seconds(8))
                let now = position.withLock { $0 }
                if now == last { print("STUCK at \(Double(now) / 1e9) s"); everyone.forEach { $0.stop() }; exit(2) }
                last = now
            }
        }
        var steps = 0
        while true {
            let reports = await settle(children, counted: mode != "uncounted")
            print("\(Double(position.withLock { $0 }) / 1e9) s | " + (await all(children, "state")).joined(separator: " | "))
            guard let (owner, next) = reports.enumerated().compactMap({ i, r in r.next.map { (i, $0) } }).min(by: { ($0.1, $0.0) < ($1.1, $1.0) }),
                  next <= seconds * 1_000_000_000 else { break }
            position.withLock { $0 = next }
            _ = await all(children, "move \(next)")
            _ = await children[owner].ask("wake \(next)")
            steps += 1
        }
        children.forEach { $0.stop() }
        FileHandle.standardError.write(Data("\(steps) steps, \(ContinuousClock.now - started) real time\n".utf8))
    }
}
