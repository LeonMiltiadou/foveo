import AppKit
import Foundation
import Testing
@testable import FoveoKit

@Suite struct SettingsTests {
    @Test func registeredDefaultsMatchTheFirstLaunchExperience() throws {
        let suite = try TestPreferences.make()
        defer { suite.remove() }
        let defaults = suite.defaults

        defaults.set(2.0, forKey: DefaultsKey.shrinkDelay)
        AppSettings.registerDefaults(in: defaults)
        #expect(defaults.double(forKey: DefaultsKey.shrinkDelay) == 2, "a saved shrink delay is left alone")
        defaults.removeObject(forKey: DefaultsKey.shrinkDelay)
        #expect(defaults.double(forKey: DefaultsKey.shrinkDelay) == 10)
        #expect(AppSettings.shrinkChoices == [1, 2, 5, 10, 0])
        #expect(defaults.integer(forKey: DefaultsKey.tidyAfterDays) == 14, "untouched shots go after two weeks")
        #expect(defaults.integer(forKey: DefaultsKey.cleanupUsedDays) == 3, "used shots go three days after their last use")
        #expect(!defaults.bool(forKey: DefaultsKey.takeOverArea))
        #expect(!defaults.bool(forKey: DefaultsKey.copyOnCapture))
        #expect(!defaults.bool(forKey: DefaultsKey.keepNativeThumbnail))
        #expect(AppSettings.isShortcutEnabled(.pin, in: defaults))
        #expect(!AppSettings.isShortcutEnabled(.four, in: defaults))
        AppSettings.setShortcutEnabled(.pin, false, in: defaults)
        #expect(!AppSettings.isShortcutEnabled(.pin, in: defaults))
        AppSettings.setShortcutEnabled(.pin, true, in: defaults)
        #expect(AppSettings.isShortcutEnabled(.pin, in: defaults))
    }

    @Test func captureShortcutsReadLikeTheMenu() {
        #expect(HotKeys.Key.allCases.map(\.label) == ["⌃⇧A", "⇧⌘4", "⇧⌘8", "⇧⌘9"])
        #expect(!HotKeys.Key.allCases.map(\.label).contains("⇧⌘7"))
    }

    /// Approved cut: menus keep area, window, full screen, Library, Settings, and clear, and lose record, Tidy, add, paste, and pins.
    /// Shortcuts live on the attributed title, so the title string alone would miss a leftover ⇧⌘7.
    @MainActor @Test func theMenuKeepsCaptureAndDropsTheRemovedItems() throws {
        let folder = try TempFolder()
        let store = ShotStore()
        store.add(try folder.file("Screenshot.png"))
        let status = StatusMenu(store: store)
        let menu = NSMenu()
        status.menuNeedsUpdate(menu)
        let titles = menu.items.map { $0.attributedTitle?.string ?? $0.title }
        let dock = status.dockMenu().items.map { $0.attributedTitle?.string ?? $0.title }
        #expect(titles.contains { $0.hasPrefix("Capture & Pin for AI") && $0.contains("⌃⇧A") })
        #expect(titles.contains { $0.hasPrefix("Capture Area") })
        #expect(titles.contains { $0.hasPrefix("Capture Window") })
        #expect(titles.contains { $0.hasPrefix("Capture Full Screen") })
        #expect(titles.contains("Open Studio"))
        #expect(!titles.contains("Open Library"))
        #expect(titles.contains("Settings…"))
        #expect(titles.contains { $0.hasPrefix("Clear Stack") })
        #expect(dock.contains { $0.hasPrefix("Clear Stack") })
        let removed = (titles + dock).filter { title in
            title.hasPrefix("Pin") || ["Record", "Tidy", "Add to Stack", "Paste to Stack"].contains { title.contains($0) }
        }
        #expect(removed.isEmpty)
        #expect(!(titles + dock).contains { $0.contains("⇧⌘7") })
    }
}
