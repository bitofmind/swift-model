import Dependencies
import SwiftModel

struct ChatAPI: Sendable {
    var post: @Sendable (_ text: String) async throws -> String
    /// Connects, and disconnects when the stream is no longer used.
    var feed: @Sendable () -> AsyncStream<String>
}
struct ServerLink: Sendable {
    var reply: @Sendable (_ client: String, _ id: String, _ text: String) -> Void
    var push: @Sendable (_ text: String) -> Void
}
struct Disconnected: Error {}
extension ChatAPI: DependencyKey { static let liveValue = ChatAPI(post: { $0 }, feed: { .finished }) }
extension ServerLink: DependencyKey { static let liveValue = ServerLink(reply: { _, _, _ in }, push: { _ in }) }
extension DependencyValues {
    var chat: ChatAPI { get { self[ChatAPI.self] } set { self[ChatAPI.self] = newValue } }
    var link: ServerLink { get { self[ServerLink.self] } set { self[ServerLink.self] = newValue } }
}

/// Takes 300 ms (of its clock) to store a message, then tells everyone. Asks everyone a
/// question every 2 s.
@Model struct Backend {
    var stored: [String] = []
    var connected: [String] = []

    func onActivate() {
        node.task {
            for number in 1... {
                try await node.continuousClock.sleep(for: .seconds(2))
                node.link.push("question \(number)")
            }
        } catch: { _ in }
    }

    func post(client: String, id: String, text: String) {
        node.task {
            try await node.continuousClock.sleep(for: .milliseconds(300))
            stored.append(text)
            node.link.push("\(stored.count):\(text)")
            node.link.reply(client, id, "stored as \(stored.count)")
        } catch: { _ in }
    }
}

/// Posts at an interval, and answers every question at once. Gives up on a reply after 2 s, and
/// saves 200 ms after the last change. "b" is offline from 5.3 s to 9 s.
@Model struct Client {
    let name: String
    let interval: Duration
    var isOnline = true
    var feed: [String] = []
    var answers = 0
    var failures = 0
    var saves: [Int] = []

    func onActivate() {
        node.task(id: isOnline) { isOnline in
            guard isOnline else { return }
            for await text in node.chat.feed() {
                feed.append(text)
                if text.hasPrefix("question") { node.task { await post("\(name) answers \(text)") } }
            }
        } catch: { _ in }
        node.forEach(Observed(initial: false) { feed.count }, cancelPrevious: true) { count in
            guard (try? await node.continuousClock.sleep(for: .milliseconds(200))) != nil else { return }
            saves.append(count)
        }
        node.task {
            for number in 1... {
                try await node.continuousClock.sleep(for: interval)
                await post("\(name)\(number)")
            }
        } catch: { _ in }
        if name == "b" {
            node.task {
                try await node.continuousClock.sleep(for: .milliseconds(5300))
                isOnline = false
                try await node.continuousClock.sleep(for: .milliseconds(3700))
                isOnline = true
            } catch: { _ in }
        }
    }

    func post(_ text: String) async {
        let clock = node.continuousClock, chat = node.chat
        let answered = await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await chat.post(text)) != nil }
            group.addTask { try? await clock.sleep(for: .seconds(2)); return false }
            defer { group.cancelAll() }
            return await group.next()!
        }
        if answered { answers += 1 } else { failures += 1 }
    }
}
