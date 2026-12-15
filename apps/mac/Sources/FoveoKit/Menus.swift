import AppKit
import SwiftUI

/// The app's menu bar menus: Foveo, Edit, View, Tools and Window.
@MainActor
enum MainMenu {
    static func install() {
        let main = NSMenu()
        main.addSubmenu(appMenu())
        main.addSubmenu(editMenu())
        main.addSubmenu(viewMenu())
        main.addSubmenu(toolsMenu())
        let windows = windowMenu()
        main.addSubmenu(windows)
        NSApp.windowsMenu = windows
        NSApp.mainMenu = main
    }

    private static func appMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(aboutItem())
        menu.addItem(checkForUpdatesItem())
        menu.addItem(.separator())
        menu.addItem(settingsItem())
        menu.addItem(studioItem())
        menu.addItem(shortcutsItem())
        menu.addItem(.separator())
        menu.addItem(withTitle: "Hide Foveo", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        menu.addItem(withTitle: "Quit Foveo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    /// Standard Edit menu: gives the editor ⌘Z, ⇧⌘Z, ⌘C and text editing shortcuts.
    private static func editMenu() -> NSMenu {
        let menu = NSMenu(title: "Edit")
        menu.addItem(withTitle: "Undo", action: #selector(UndoActions.undo(_:)), keyEquivalent: "z")
        let redo = menu.addItem(withTitle: "Redo", action: #selector(UndoActions.redo(_:)), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(.separator())
        menu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        menu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        menu.addItem(withTitle: "Delete", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return menu
    }

    /// Zoom for the editors, found through the responder chain: the screenshot canvas, or the window that holds the
    /// video editor. Greyed out anywhere else. ⌘= zooms in too, since that's the key ⌘+ lives on.
    static func viewMenu() -> NSMenu {
        let menu = NSMenu(title: "View")
        menu.addItem(withTitle: "Zoom In", action: #selector(ZoomActions.zoomIn(_:)), keyEquivalent: "+")
        let equals = menu.addItem(withTitle: "Zoom In", action: #selector(ZoomActions.zoomIn(_:)), keyEquivalent: "=")
        equals.isHidden = true
        // Hidden items skip their key equivalent otherwise.
        equals.allowsKeyEquivalentWhenHidden = true
        menu.addItem(withTitle: "Zoom Out", action: #selector(ZoomActions.zoomOut(_:)), keyEquivalent: "-")
        menu.addItem(withTitle: "Actual Size", action: #selector(ZoomActions.zoomActualSize(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Zoom to Fit", action: #selector(ZoomActions.zoomToFit(_:)), keyEquivalent: "0")
        return menu
    }

    /// The editor's tools and its rarer actions, so the toolbar stays to the five everyday tools.
    static func toolsMenu() -> NSMenu {
        let menu = NSMenu(title: "Tools")
        for tool in Tool.offered {
            // Shown rather than bound: a bare letter as a key equivalent would fire while typing a note.
            let item = ClosureMenuItem.hinted(tool.title, hint: tool.key.uppercased(),
                                              action: #selector(EditorActions.chooseTool(_:)))
            item.representedObject = tool.rawValue
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Reset Crop", action: #selector(EditorActions.resetCrop(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Save Edits Into Image", action: #selector(EditorActions.flattenEdits(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Remove All Annotations", action: #selector(EditorActions.removeAllAnnotations(_:)), keyEquivalent: "")
        return menu
    }

    private static func windowMenu() -> NSMenu {
        let menu = NSMenu(title: "Window")
        menu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        return menu
    }

    /// Shared Foveo window routes for app and Dock menus.
    static func studioItem() -> NSMenuItem {
        let item = ClosureMenuItem(title: "Open Foveo") { FoveoStudioWindow.show() }
        item.keyEquivalent = "l"
        item.image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)
        return item
    }

    /// Settings → About in the Foveo window: the version, updates and the setup guide.
    static func aboutItem() -> NSMenuItem {
        ClosureMenuItem(title: "About Foveo") { FoveoStudioWindow.showSettings(.about) }
    }

    /// Settings open inside the Foveo window, on the tab you used last.
    static func settingsItem(open: @escaping @MainActor () -> Void = { FoveoStudioWindow.showSettings() }) -> NSMenuItem {
        let item = ClosureMenuItem(title: "Settings…") { open() }
        item.keyEquivalent = ","
        return item
    }

    /// Studio → Hands, from the menu bar.
    static func handsItem(open: @escaping @MainActor () -> Void = { FoveoStudioWindow.showHands() }) -> NSMenuItem {
        let item = ClosureMenuItem(title: "Hands…") { open() }
        item.image = NSImage(systemSymbolName: "hand.point.up.left", accessibilityDescription: nil)
        return item
    }

    static func shortcutsItem() -> NSMenuItem {
        let item = ClosureMenuItem(title: "Keyboard Shortcuts…") { KeyboardShortcuts.shared.toggle() }
        item.keyEquivalent = "/"
        return item
    }

    static func checkForUpdatesItem(updater: Updater? = nil) -> NSMenuItem {
        let updater = updater ?? .shared
        let item = ClosureMenuItem(title: "Check for Updates…") { updater.checkForUpdates() }
        item.isEnabled = !updater.isActive || updater.canCheckForUpdates
        return item
    }
}

/// The responder chain's Undo and Redo actions, which AppKit doesn't declare for Swift.
@objc private protocol UndoActions {
    func undo(_ sender: Any?)
    func redo(_ sender: Any?)
}

/// The View menu's zoom actions, found through the responder chain.
@objc protocol ZoomActions {
    func zoomIn(_ sender: Any?)
    func zoomOut(_ sender: Any?)
    func zoomToFit(_ sender: Any?)
    func zoomActualSize(_ sender: Any?)
}

/// The editor canvas's Tools menu actions, found through the responder chain.
@objc private protocol EditorActions {
    func chooseTool(_ sender: Any?)
    func resetCrop(_ sender: Any?)
    func flattenEdits(_ sender: Any?)
    func removeAllAnnotations(_ sender: Any?)
}

private extension NSMenu {
    func addSubmenu(_ submenu: NSMenu) {
        let item = NSMenuItem()
        item.submenu = submenu
        addItem(item)
    }
}

/// The menu bar icon's menu, rebuilt each time it opens so it always matches the stack.
/// Also builds the Dock icon's menu, which shares the capture items.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let store: ShotStore

    /// Sizes the Recently Dismissed thumbnails.
    private static let recentThumbnailSize = NSSize(width: 32, height: 20)

    init(store: ShotStore) {
        self.store = store
    }

    private let panel = NSPopover()
    private let send = SendPresentation()

    @objc func clicked(_ button: NSStatusBarButton) {
        guard Outside.allows("menubar-panel") else { return }
        if send.popover.isShown { send.popover.performClose(nil); return }
        if NSApp.currentEvent?.type == .rightMouseUp || NSEvent.modifierFlags.contains(.control) {
            panel.close()
            let menu = NSMenu()
            menu.delegate = self
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY), in: button)
            return
        }
        if panel.isShown { panel.close(); return }
        LibraryIndex.shared.start()
        let view = MenuBarPanel(index: .shared, store: store, close: { [weak self] in
            self?.panel.close()
        }, send: { [weak self, weak button] shot in
            guard let self, let button, Outside.allows("send-to-ai") else { return }
            panel.close()
            send.prepare(.init(shots: [shot])) {}
            send.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        })
        let host = NSHostingController(rootView: view)
        panel.contentViewController = host
        panel.contentSize = host.view.fittingSize
        panel.behavior = .transient
        panel.animates = false
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // Items say for themselves whether they can be used (Clear Stack); don't let AppKit re-enable them.
        menu.autoenablesItems = false
        addCaptureItems(to: menu)
        menu.addItem(.separator())
        addStackItems(to: menu)
        menu.addItem(recentlyDismissedItem())
        menu.addItem(.separator())
        menu.addItem(MainMenu.studioItem())
        menu.addItem(MainMenu.handsItem())
        menu.addItem(MainMenu.settingsItem())
        menu.addItem(.separator())
        menu.addItem(MainMenu.checkForUpdatesItem())
        menu.addItem(ClosureMenuItem(title: "Setup Guide…") { WelcomeWindow.show() })
        menu.addItem(MainMenu.shortcutsItem())
        menu.addItem(ClosureMenuItem(title: "Quit Foveo") { NSApp.terminate(nil) })
    }

    /// Clicking and holding the Dock icon: the capture items, and clearing the stack.
    func dockMenu() -> NSMenu {
        let menu = NSMenu()
        addCaptureItems(to: menu)
        menu.addItem(.separator())
        menu.addItem(MainMenu.studioItem())
        if !store.shots.isEmpty {
            menu.addItem(ClosureMenuItem(title: "Clear Stack (\(store.shots.count))") { [weak self] in self?.store.clearAll() })
        }
        return menu
    }

    private func addCaptureItems(to menu: NSMenu) {
        let pinHint = AppSettings.isShortcutEnabled(.pin) ? HotKeys.Key.pin.label : nil
        menu.addItem(ClosureMenuItem(title: HotKeys.Key.pin.summary, hint: pinHint) {
            CaptureController.shared.start(.area, pin: true)
        })
        let areaHint = AppSettings.takeOverArea ? HotKeys.Key.four.label : nil
        menu.addItem(ClosureMenuItem(title: "Capture Area", hint: areaHint) { CaptureController.shared.start(.area) })
        let windowHint = AppSettings.isShortcutEnabled(.eight) ? HotKeys.Key.eight.label : nil
        menu.addItem(ClosureMenuItem(title: "Capture Window", hint: windowHint) { CaptureController.shared.start(.window) })
        let screenHint = AppSettings.isShortcutEnabled(.nine) ? HotKeys.Key.nine.label : nil
        menu.addItem(ClosureMenuItem(title: "Capture Full Screen", hint: screenHint) { CaptureController.shared.captureFullScreen() })
        menu.addItem(ClosureMenuItem(title: "macOS Screenshot Toolbar…", hint: "⇧⌘5") { SystemScreenshotToolbar.open() })
    }

    private func addStackItems(to menu: NSMenu) {
        let count = store.shots.count
        // With nothing on the stack, the quickest way back to what you just cleared goes first.
        if count == 0, let last = store.recent.first(where: \.exists) {
            let back = ClosureMenuItem(title: "Bring Back Last Shot") { [weak self] in self?.store.restore(last) }
            back.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: nil)
            menu.addItem(back)
        }
        if count > 1 {
            menu.addItem(ClosureMenuItem(title: store.showsWholeStack ? "Collapse Stack" : "Expand Stack") { [weak self] in self?.store.toggleExpanded() })
        }
        if store.customOrigin != nil {
            menu.addItem(ClosureMenuItem(title: "Put Stack Back in Corner") { [weak self] in self?.store.customOrigin = nil })
        }
        let clear = ClosureMenuItem(title: count > 0 ? "Clear Stack (\(count))" : "Stack is empty") { [weak self] in self?.store.clearAll() }
        clear.isEnabled = count > 0
        menu.addItem(clear)
    }

    private func recentlyDismissedItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Recently Dismissed", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        let recent = store.recent.filter(\.exists)
        if recent.isEmpty {
            let empty = NSMenuItem(title: "Nothing yet", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
        } else {
            for shot in recent {
                let entry = ClosureMenuItem(title: shot.url.deletingPathExtension().lastPathComponent) { [weak self] in self?.store.restore(shot) }
                entry.image = Self.thumbnailIcon(for: shot)
                submenu.addItem(entry)
            }
            submenu.addItem(.separator())
            submenu.addItem(ClosureMenuItem(title: "Bring All Back") { [weak self] in self?.store.restoreAllRecent() })
        }
        item.submenu = submenu
        return item
    }

    private static func thumbnailIcon(for shot: Shot) -> NSImage? {
        guard let thumb = shot.thumbnail else { return nil }
        return NSImage(size: recentThumbnailSize, flipped: false) { rect in
            thumb.draw(in: rect.aspectFit(thumb.size))
            return true
        }
    }
}

/// A menu item that runs a closure, with an optional shortcut shown greyed out after the title.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, hint: String? = nil, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        // Shown rather than bound: the shortcuts are global hot keys, not menu key equivalents.
        if let hint { attributedTitle = Self.title(title, hint: hint) }
    }

    /// A responder-chain item with its shortcut shown beside the title rather than bound.
    static func hinted(_ title: String, hint: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.attributedTitle = self.title(title, hint: hint)
        return item
    }

    private static func title(_ title: String, hint: String) -> NSAttributedString {
        let text = NSMutableAttributedString(string: title)
        text.append(NSAttributedString(
            string: "   \(hint)",
            attributes: [.foregroundColor: NSColor.secondaryLabelColor, .font: NSFont.menuFont(ofSize: 0)]
        ))
        return text
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func fire() { ActivityLog.via("menu") { handler() } }
}

/// Settings › Advanced › Uninstall Foveo…: removes the app and puts the Mac back the way it was, using the
/// same script as `scripts/uninstall.sh` (copied into the app when it's built). Screenshots stay put.
@MainActor
enum Uninstaller {
    static func confirmAndRun() {
        guard Outside.allows("uninstall-prompt") else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Uninstall Foveo?"
        alert.informativeText = """
        This quits Foveo, deletes the app and its settings, and puts your Mac's screenshot settings and ⇧⌘4 back \
        the way they were before you installed it.

        Your screenshots and annotations stay where they are.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Uninstall")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let script = Bundle.main.url(forResource: "uninstall", withExtension: "sh") else {
            Log.app.error("uninstall.script-missing")
            return
        }
        Log.app.notice("uninstall.start")
        // Runs on its own: the script quits this app partway through.
        Shell.run("/bin/zsh", [script.path], wait: false)
    }
}
