import AppKit
import Foundation
import Testing
@testable import Fast

// The diary's words found by their page through `wordkeys`, not by reading
// the whole FTS5 table: every write keeps the two in step, and a file from
// before is filled once. Fixture data only, a diary in a temporary folder.
struct DiaryWordKeysTests {
    static func diary() -> (Diary, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wordkeys-" + UUID().uuidString)
        return (Diary.scratch(folder.appendingPathComponent("diary.sqlite")), folder)
    }

    static func onQueue<T: Sendable>(_ diary: Diary, _ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in diary.queue.async { done.resume(returning: body()) } }
    }

    /// Every row of words has its key and kind in `wordkeys`, and nothing more.
    static func inStep(_ diary: Diary) async -> Bool {
        await onQueue(diary) {
            let words = diary.query("SELECT rowid, key, kind FROM words ORDER BY rowid", []).map { "\($0.values)" }
            let keys = diary.query("SELECT id, key, kind FROM wordkeys ORDER BY id", []).map { "\($0.values)" }
            return words == keys
        }
    }

    static let text = (1...6).map { "Paragraph \($0) of the article says something long enough to be a passage of its own, words and more words to read." }
        .joined(separator: "\n")

    @Test func writesKeepWordKeysInStep() async throws {
        let (diary, folder) = Self.diary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let one = URL(string: "https://one.example/article")!, two = URL(string: "https://two.example/")!
        await diary.plant([
            Diary.Planted(url: one, title: "First article", at: Date(timeIntervalSinceNow: -3_600), text: Self.text),
            Diary.Planted(url: two, title: "Second", at: Date(timeIntervalSinceNow: -1_800)),
        ])
        #expect(await Self.inStep(diary))
        let key = Diary.key(one)
        let first = Diary.passages(of: Self.text).first
        let read = await Self.onQueue(diary) {
            diary.string("SELECT body FROM words WHERE rowid = (SELECT MIN(id) FROM wordkeys WHERE key = ? AND kind = 1)", [key])
        }
        #expect(read == first)

        // A new name replaces the old one, and only that row.
        diary.retitle(one, "Renamed article")
        let names = await Self.onQueue(diary) {
            diary.strings("SELECT w.title FROM wordkeys k CROSS JOIN words w ON w.rowid = k.id WHERE k.key = ? AND k.kind = 0", [key])
        }
        #expect(names == ["Renamed article"])
        #expect(await Self.inStep(diary))

        // Read again, the passages are replaced.
        diary.read(one, text: "Only this one passage now, long enough to count as what the page says about itself today.")
        let passages = await Self.onQueue(diary) { diary.int("SELECT COUNT(*) FROM wordkeys WHERE key = ? AND kind = 1", [key]) }
        #expect(passages == 1)
        #expect(await Self.inStep(diary))

        // Taken and given back, as forgetting with ⌘Z does.
        let taken: Diary.Taken = await withCheckedContinuation { done in diary.take(keys: [key]) { done.resume(returning: $0) } }
        #expect(taken.words.count == 2)
        let gone = await Self.onQueue(diary) { diary.int("SELECT COUNT(*) FROM wordkeys WHERE key = ?", [key]) }
        #expect(gone == 0)
        #expect(await Self.inStep(diary))
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in diary.giveBack(taken) { done.resume() } }
        #expect(await Self.inStep(diary))
        let back = await Self.onQueue(diary) { diary.wordRows(key).count }
        #expect(back == 2)

        // Still found by its words.
        let hits = await diary.pages("Renamed")
        #expect(hits.contains { $0.url == one })
    }

    @Test func aFileWithoutWordKeysIsFilledOnce() async throws {
        let (diary, folder) = Self.diary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = URL(string: "https://old.example/page")!
        await diary.plant([Diary.Planted(url: url, title: "Old page", at: Date(timeIntervalSinceNow: -600), text: Self.text)])
        let before = await Self.onQueue(diary) { () -> Int64? in
            diary.exec("DELETE FROM wordkeys; DELETE FROM meta WHERE k = 'wordkeys'")
            return diary.int("SELECT COUNT(*) FROM words", [])
        }
        let reopened = Diary.scratch(folder.appendingPathComponent("diary.sqlite"))
        let after = await Self.onQueue(reopened) { reopened.int("SELECT COUNT(*) FROM wordkeys", []) }
        #expect(after == before)
        #expect(await Self.inStep(reopened))
    }
}
