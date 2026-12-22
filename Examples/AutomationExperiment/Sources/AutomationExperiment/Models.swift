import Dependencies
import SwiftModel

struct ChatAPI: Sendable {
    var post: @Sendable (_ text: String) async throws -> String
    var feed: @Sendable () -> AsyncStream<String>
}
struct ServerLink: Sendable {
    var reply: @Sendable (_ client: Int, _ id: String, _ text: String) -> Void
    var push: @Sendable (_ text: String) -> Void
}
extension ChatAPI: DependencyKey { static let liveValue = ChatAPI(post: { $0 }, feed: { .finished }) }
extension ServerLink: DependencyKey { static let liveValue = ServerLink(reply: { _, _, _ in }, push: { _ in }) }
extension DependencyValues {
    var chat: ChatAPI { get { self[ChatAPI.self] } set { self[ChatAPI.self] = newValue } }
    var link: ServerLink { get { self[ServerLink.self] } set { self[ServerLink.self] = newValue } }
}

/// Takes 300 ms (of its clock) to store a message, then tells everyone.
@Model struct Backend {
    var stored: [String] = []

    func post(client: Int, id: String, text: String) {
        node.task {
            try await node.continuousClock.sleep(for: .milliseconds(300))
            stored.append(text)
            node.link.push("\(stored.count):\(text)")
            node.link.reply(client, id, "stored as \(stored.count)")
        } catch: { _ in }
    }
}

/// Posts at an interval. Gives up on an answer after 2 s, and saves 1 s after the last change.
@Model struct Client {
    let name: String
    let interval: Duration
    var feed: [String] = []
    var answers = 0
    var timeouts = 0
    var saves: [Int] = []

    func onActivate() {
        node.forEach(node.chat.feed()) { feed.append($0) }
        node.forEach(Observed(initial: false) { feed.count }, cancelPrevious: true) { count in
            guard (try? await node.continuousClock.sleep(for: .seconds(1))) != nil else { return }
            saves.append(count)
        }
        node.task {
            for number in 1... {
                try await node.continuousClock.sleep(for: interval)
                let clock = node.continuousClock, chat = node.chat, text = "\(name)\(number)"
                let answered = await withTaskGroup(of: Bool.self) { group in
                    group.addTask { (try? await chat.post(text)) != nil }
                    group.addTask { try? await clock.sleep(for: .seconds(2)); return false }
                    defer { group.cancelAll() }
                    return await group.next()!
                }
                if answered { answers += 1 } else { timeouts += 1 }
            }
        } catch: { _ in }
    }
}
