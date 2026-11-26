import Foundation
import Testing
@testable import Fast

/// Only what a chat says or how it stands makes it newer (Chats.keep): its
/// answer read or a model picked keeps its time and its place in the list.
@MainActor
struct ChatKeepTests {
    private func chats() -> Chats {
        Chats(folder: FileManager.default.temporaryDirectory.appendingPathComponent("chat-keep-" + UUID().uuidString))
    }

    private func chat(_ id: String, items: [ChatItem] = [], updated: Date) -> Chat {
        Chat(id: id, title: id, began: .newTabs, cli: "claude", model: nil, thread: nil, items: items,
             state: "done", answer: "", started: ChatTests.t0, updated: updated)
    }

    @Test func readOrModelKeepsItsTimeAndPlace() {
        let chats = chats()
        chats.keep(chat("a", updated: ChatTests.t0))
        chats.keep(chat("b", updated: ChatTests.t0.addingTimeInterval(60)))
        var read = chat("a", updated: ChatTests.t0.addingTimeInterval(600))
        read.unread = true
        read.model = "opus"
        chats.keep(read)
        #expect(chats.all.map(\.id) == ["b", "a"])
        #expect(chats.chat("a")?.updated == ChatTests.t0)
        #expect(chats.chat("a")?.model == "opus")
    }

    @Test func aNewStepMakesItNewest() {
        let chats = chats()
        chats.keep(chat("a", updated: ChatTests.t0))
        chats.keep(chat("b", updated: ChatTests.t0.addingTimeInterval(60)))
        let later = ChatTests.t0.addingTimeInterval(600)
        chats.keep(chat("a", items: [ChatItem(id: "m", kind: .message, text: "Found.")], updated: later))
        #expect(chats.all.map(\.id) == ["a", "b"])
        #expect(chats.chat("a")?.updated == later)
    }

    @Test func nothingNewPublishesNothing() {
        let chats = chats()
        chats.keep(chat("a", updated: ChatTests.t0))
        var sent = 0
        let watch = chats.objectWillChange.sink { sent += 1 }
        chats.keep(chat("a", updated: ChatTests.t0.addingTimeInterval(5)))
        watch.cancel()
        #expect(sent == 0)
    }
}
