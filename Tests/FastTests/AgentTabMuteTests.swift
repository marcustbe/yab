import AppKit
import Foundation
import Testing
import WebKit
@testable import Fast

/// Yap: a tab an agent opens comes in muted; kept by the person, it gets
/// its sound back unless they changed the mute themselves.
@MainActor
@Suite(.serialized)
struct AgentTabMuteTests {
    private func world(_ body: (Browser, Tab) throws -> Void) throws {
        _ = NSApplication.shared
        let id = UUID()
        let browser = Browser(windowID: id)
        defer {
            browser.letGo()
            try? FileManager.default.removeItem(at: Store.file("session-window-\(id.uuidString).json"))
        }
        let tab = Tab(configuration: Web.configuration(store: Spaces.store(for: browser.spaceID)))
        browser.prepare(tab)
        tab.restore(url: URL(string: "http://127.0.0.1:9/agent")!, title: "Agent")
        browser.lay([tab])
        try body(browser, tab)
    }

    @Test func anAgentsTabComesInMuted() throws {
        try #require(AudioWatch.canMute)
        try world { _, tab in
            #expect(!tab.muted)
            tab.agent = Agents.script
            #expect(tab.muted, "an agent's tab is silenced as it comes")
            tab.agent = nil
            #expect(!tab.muted, "kept by the person, its sound comes back")
        }
    }

    @Test func thePersonsOwnMuteStays() throws {
        try #require(AudioWatch.canMute)
        try world { _, tab in
            tab.agent = Agents.script
            tab.mute(false)
            tab.mute(true)
            tab.agent = nil
            #expect(tab.muted, "muted by the person, it stays muted when kept")
        }
        try world { _, tab in
            tab.mute(true)
            tab.agent = Agents.script
            tab.agent = nil
            #expect(tab.muted, "already muted before the agent, it stays muted")
        }
    }
}
