import AppKit
import Testing
@testable import Fast

/// Work kept from one key to the next must answer exactly as it did made fresh.
@MainActor @Suite(.serialized)
struct KeystrokeCacheTests {
    @Test func splitOnceMatchesTheSameAsSplitEachTime() {
        let url = URL(string: "https://open.spotify.com/collection")!
        let names = SavedPageMatch.names(title: "My Spotify Library", url: url)
        for text in ["sp", "sp lib", "pot", "open", "", "  ", "Lib SP"] {
            #expect(SavedPageMatch.matches(Wording.split(text.lowercased()), names: names)
                == SavedPageMatch.matches(text, title: "My Spotify Library", url: url))
        }
    }

    @Test func bookmarksAreIndexedOncePerChange() {
        let bookmarks = Bookmarks.shared
        let first = SavedPageIndex.entries(of: bookmarks)
        let builds = SavedPageIndex.builds
        let again = SavedPageIndex.entries(of: bookmarks)
        #expect(SavedPageIndex.builds == builds)
        #expect(again.map(\.key) == first.map(\.key))
    }

    @Test func settingsRowsArePreparedOnceAndAgainWhenTheyChange() {
        let prepared = SettingsPrepared.shared(for: .main)
        let found = SettingsResult.search("dark")
        let builds = prepared.builds
        #expect(SettingsResult.search("dark") == found)
        #expect(SettingsResult.search("tabs").rows.isEmpty == false)
        #expect(prepared.builds == builds)

        // A shortcut given new keys is a row whose words changed.
        let item = SettingsItem(id: "cache-test-row", page: .general, title: "Cache Test Row", words: "alpha")
        #expect(prepared.of(item).score("alpha") == item.score("alpha"))
        let changed = SettingsItem(id: "cache-test-row", page: .general, title: "Cache Test Row", words: "beta")
        #expect(prepared.of(changed).score("beta") != nil)
        #expect(prepared.of(changed).score("alpha") == nil)
    }

    @Test func menuTitleMembershipMatchesTheTable() {
        for action in Shortcut.Action.allCases {
            #expect(Shortcut.menuTitled.contains(action) == (Shortcut.titles[action] != nil))
            #expect(Shortcut.title(action) == Shortcut.titles[action])
        }
    }

    @Test func darkIconAnswerFollowsTheImageNotItsAddress() {
        func icon(_ color: NSColor) -> NSImage {
            NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
                color.setFill(); rect.fill(); return true
            }
        }
        #expect(ActionIcons.inky(icon(.black)))
        #expect(!ActionIcons.inky(icon(.white)))
        for _ in 0..<300 { _ = ActionIcons.inky(icon(.white)) }
        #expect(ActionIcons.inky(icon(.black)))
    }
}
