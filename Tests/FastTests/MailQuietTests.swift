import Foundation
import Testing
@testable import Fast
@testable import MailCore

// What a sync with nothing new leaves alone (overnight scan 5): threads
// read before aren't read again, ops still waiting aren't news, and the
// counts read from the threads' tallies say what the messages do.
struct MailQuietTests {
    static let me = MailPerson(name: "Me", address: "me@example.com")
    static let dana = MailPerson(name: "Dana", address: "dana@example.com")

    func store() -> (MailStore, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mail-quiet-" + UUID().uuidString)
        let store = MailStore(file: folder.appendingPathComponent("mail.sqlite"))
        store.set("me", Self.me.address)
        store.set("sense-version", "8:rules")
        return (store, folder)
    }

    func mail(_ id: String, _ thread: String, from: MailPerson, text: String, ago: TimeInterval, labels: Set<String> = ["INBOX"]) -> MailMessage {
        MailMessage(id: id, thread: thread, from: from, to: [from == Self.me ? Self.dana : Self.me], subject: "Q3", snippet: text,
                    date: Date().addingTimeInterval(-ago), labels: labels, text: text)
    }

    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func add() { lock.withLock { n += 1 } }
        var value: Int { lock.withLock { n } }
    }

    @Test func aThreadReadBeforeIsNotSaidChangedAgain() async {
        let (store, folder) = store()
        defer { try? FileManager.default.removeItem(at: folder) }
        store.put([mail("a", "t", from: Self.dana, text: "Can you send the numbers by Friday?", ago: 3600)])
        let first = Count()
        await MailSense.run(store, model: false, changed: { first.add() })
        #expect(first.value == 1)
        #expect(store.sensed("t")?.message == "a")
        // Nothing new: nothing kept, nothing said.
        let second = Count()
        await MailSense.run(store, model: false, changed: { second.add() })
        #expect(second.value == 0)
        #expect(store.sensed("t")?.message == "a")
        // Their next mail is read.
        store.put([mail("b", "t", from: Self.dana, text: "Any news on the numbers?", ago: 60)])
        let third = Count()
        await MailSense.run(store, model: false, changed: { third.add() })
        #expect(third.value == 1)
        #expect(store.sensed("t")?.message == "b")
    }

    @Test func lastFromOthersByThread() {
        let (store, folder) = store()
        defer { try? FileManager.default.removeItem(at: folder) }
        store.put([mail("a", "t", from: Self.dana, text: "One", ago: 300), mail("b", "t", from: Self.dana, text: "Two", ago: 200),
                   mail("c", "t", from: Self.me, text: "Mine", ago: 100, labels: ["SENT"]),
                   mail("d", "u", from: Self.me, text: "Only mine", ago: 100, labels: ["SENT"])])
        let newest = store.lastFromOthers(["t", "u"])
        #expect(newest == ["t": "b"])
        #expect(newest["t"] == store.lastFromOthers("t"))
    }

    @Test func unreadThreadsCountsInboxMailUnread() {
        let (store, folder) = store()
        defer { try? FileManager.default.removeItem(at: folder) }
        store.put([mail("a", "t", from: Self.dana, text: "Unread", ago: 300, labels: ["INBOX", "UNREAD"]),
                   mail("b", "t", from: Self.dana, text: "Unread too", ago: 200, labels: ["INBOX", "UNREAD"]),
                   mail("c", "u", from: Self.dana, text: "Read", ago: 200, labels: ["INBOX"]),
                   mail("d", "v", from: Self.dana, text: "Archived", ago: 200, labels: ["UNREAD"])])
        #expect(store.unreadThreads() == 1)
    }

    @Test func opsStillWaitingAreKnownBySeq() {
        let (store, folder) = store()
        defer { try? FileManager.default.removeItem(at: folder) }
        store.put([mail("a", "t", from: Self.dana, text: "Hi", ago: 300)])
        let seq = MailOps.act(.archive, thread: "t", after: 3600, in: store)
        let waiting = store.opSeqs
        #expect(waiting == [seq])
        #expect(store.pending(waiting).count == waiting.count)
        #expect(MailOps.undo(seq, in: store))
        #expect(store.pending(waiting).isEmpty)
    }

    @Test func aPromiseThreadUnchangedIsNotReadAgain() {
        let (store, folder) = store()
        defer { try? FileManager.default.removeItem(at: folder) }
        store.put([mail("a", "q", from: Self.dana, text: "Can you send the Q3 numbers?", ago: 50 * 3600),
                   mail("b", "q", from: Self.me, text: "Sure, I'll send them by Friday once the close is done.", ago: 48 * 3600,
                        labels: ["SENT"])])
        #expect(MailPromise.run(store))
        #expect(store.promisesRead["q"] != nil)
        #expect(!MailPromise.run(store))
        #expect(MailPromise.open(in: store).count == 1)
        // A new mail in it is read: numbers keep a promise of numbers.
        store.put([mail("c", "q", from: Self.me, text: "September: 48,210 monthly users, $61.4k revenue.", ago: 3600, labels: ["SENT"])])
        MailPromise.run(store)
        #expect(MailPromise.open(in: store).isEmpty)
    }
}
