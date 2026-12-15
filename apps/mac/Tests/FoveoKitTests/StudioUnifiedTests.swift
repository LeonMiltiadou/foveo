import AppKit
import SwiftUI
import Testing
@testable import FoveoKit

/// One Foveo window: Hands and Settings live inside Studio, and every way in lands there. Inert throughout,
/// so nothing here ever reaches the screen.
@MainActor
@Suite(.serialized) struct StudioUnifiedTests {
    /// Runs a menu item's action the way a click would.
    private func click(_ item: NSMenuItem) {
        let menu = NSMenu()
        menu.addItem(item)
        menu.performActionForItem(at: 0)
    }

    @Test func everyWayIntoSettingsAndHandsOpensStudio() throws {
        Outside.makeInert()
        let windows = NSApplication.shared.windows.count
        let blocked = Outside.blocked.count
        let status = StatusMenu(store: ShotStore())
        let menu = NSMenu()
        status.menuNeedsUpdate(menu)
        func item(_ title: String) throws -> NSMenuItem {
            let found = try #require(menu.items.first { $0.title == title }, "\(title) in the menu bar menu")
            menu.removeItem(found)
            return found
        }

        let settings = MainMenu.settingsItem()
        #expect(settings.keyEquivalent == "," && settings.keyEquivalentModifierMask == .command)
        // nil: Settings on whichever tab was used last.
        let routes: [(String, () throws -> Void, StudioPage?)] = [
            ("⌘, Settings…", { self.click(settings) }, nil),
            ("Menu bar Hands…", { self.click(try item("Hands…")) }, .hands),
            ("Menu bar Settings…", { self.click(try item("Settings…")) }, nil),
            ("About Foveo", { self.click(MainMenu.aboutItem()) }, .settings(.about)),
            ("Hub card, Inbox, Send to AI", { FoveoStudioWindow.showSettings(.connections) }, .settings(.connections)),
            ("Connections → Open Hands", { FoveoStudioWindow.showHands() }, .hands),
        ]
        for (name, open, page) in routes {
            try open()
            if let page {
                #expect(FoveoStudioWindow.requested == page, "\(name)")
            } else if case .settings = FoveoStudioWindow.requested {
            } else {
                Issue.record("\(name) should open Settings, not \(String(describing: FoveoStudioWindow.requested))")
            }
            #expect(Outside.blocked.last == "library-window", "\(name) goes through the Foveo window")
        }
        #expect(!Outside.blocked.dropFirst(blocked).contains("settings-window"), "no second Settings window")
        #expect(NSApplication.shared.windows.count == windows, "nothing opened")
    }

    @Test func sidebarSwitchesBetweenEveryPage() throws {
        Outside.makeInert()
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let state = StudioState(defaults: preferences.defaults)
        #expect(state.page == .captures(.all))

        #expect(state.perform(.inbox) && state.page == .inbox)
        #expect(state.perform(.hands) && state.page == .hands)
        #expect(!state.perform(.search), "Hands has no search field")
        #expect(!state.perform(.refresh))
        #expect(state.perform(.settings) && state.page == .settings(.general))
        #expect(!state.perform(.search), "Settings has no search field")

        for section in SettingsSection.allCases {
            state.navigate(.settings(section))
            #expect(state.page == .settings(section))
            #expect(state.settingsSection == section)
        }
        state.navigate(.settings(.connections))
        #expect(state.perform(.captures) && state.page == .captures(.all))
        #expect(state.perform(.settings) && state.page == .settings(.connections), "Settings reopens on the last tab")
        #expect(StudioState(defaults: preferences.defaults).settingsSection == .connections, "and remembers it")

        #expect([StudioPage.captures(.all), .inbox, .hands, .settings(.about)].map(\.title)
                == ["Captures", "Inbox", "Hands", "Settings"])
        #expect(StudioPage.captures(.all).hasSearch && StudioPage.inbox.hasSearch)
        #expect(!StudioPage.hands.hasSearch && !StudioPage.settings(.general).hasSearch)
    }

    @Test func theShortcutsSheetListsTheStudioPages() {
        let rows = ShortcutSection.window.rows.map { ($0.keys, $0.action) }
        #expect(rows.contains { $0 == (["⌘1"], "Captures") })
        #expect(rows.contains { $0 == (["⌘2"], "AI Inbox") })
        #expect(rows.contains { $0 == (["⌘3"], "Hands") })
        #expect(rows.contains { $0 == (["⌘,"], "Settings") })
        #expect(Set(StudioCommand.allCases.map(\.rawValue)).isSuperset(of: ["1", "2", "3", ","]))
    }

    @Test func handsPillFollowsTheSnapshotAndCopyNeedsAReadyAgent() {
        let off = HandsSettingsModel(snapshot: HandsSettingsSnapshot(enabled: false, accessibility: true))
        off.peek()
        #expect(!off.snapshot.enabled, "a fixed snapshot never reads the disk")
        var ready = HandsSettingsSnapshot(enabled: true, accessibility: true)
        #expect(!ready.canCopyTestPrompt, "no agent yet")
        ready.agents = [HandsAgentRow(name: "Claude Code", state: .liveWithHands, live: true)]
        #expect(ready.canCopyTestPrompt)
        ready.accessibility = false
        #expect(!ready.canCopyTestPrompt)
    }

    /// The separate Settings window is gone for good: nothing in the app builds one.
    @Test func noCodePathBuildsASecondSettingsWindow() throws {
        let folder = DevApp.root.appendingPathComponent("Sources/FoveoKit")
        let files = try #require(FileManager.default.enumerator(atPath: folder.path)).compactMap { $0 as? String }
        for file in files where file.hasSuffix(".swift") {
            let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains("SettingsWindowController"), "\(file)")
            #expect(!text.contains("\"settings-window\""), "\(file)")
            #expect(!text.contains("orderFrontStandardAboutPanel"), "\(file): About lives in Settings")
        }
    }
}
