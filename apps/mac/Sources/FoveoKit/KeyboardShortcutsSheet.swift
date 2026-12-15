import AppKit
import SwiftUI

/// The Keyboard Shortcuts sheet (⌘/ or ?): over the Foveo window you're in, or on its own.
@MainActor
final class KeyboardShortcuts {
    static let shared = KeyboardShortcuts()
    private(set) var panel: NSWindow?
    /// Inert runs never put the sheet on screen, so there it counts as up until it's closed.
    var isShown: Bool { panel.map { Outside.isInert || $0.isVisible } ?? false }

    func toggle(over window: NSWindow? = nil) {
        if isShown { close() } else { show(over: window ?? NSApp.keyWindow) }
    }

    private func show(over window: NSWindow?) {
        let panel = ShortcutsPanel()
        self.panel = panel
        guard Outside.allows("shortcuts") else { return }
        if let host = window as? FoveoWindow, host.isVisible, host.attachedSheet == nil {
            host.beginSheet(panel)
        } else {
            NSApp.activate()
            panel.center()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func close() {
        guard let panel else { return }
        self.panel = nil
        panel.sheetParent?.endSheet(panel)
        panel.orderOut(nil)
    }
}

private final class ShortcutsPanel: FoveoWindow {
    init() {
        super.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = "Keyboard Shortcuts"
        isReleasedWhenClosed = false
        backgroundColor = MacChrome.windowNS
        let host = NSHostingView(rootView: KeyboardShortcutsView { KeyboardShortcuts.shared.close() })
        contentView = host
        setContentSize(host.fittingSize)
    }

    override func performClose(_ sender: Any?) { KeyboardShortcuts.shared.close() }
}

/// Every shortcut Foveo answers to, as the sheet lists them.
struct ShortcutSection: Identifiable {
    struct Row: Identifiable {
        var keys: [String]
        var action: String
        var id: String { action }
    }

    var title: String
    var rows: [Row]
    var id: String { title }

    private static func row(_ keys: String..., does action: String) -> Row { Row(keys: keys, action: action) }

    @MainActor static var global: ShortcutSection {
        let keys = HotKeys.Key.allCases.filter { $0 == .four ? AppSettings.takeOverArea : AppSettings.isShortcutEnabled($0) }
        return ShortcutSection(title: "Global Capture", rows: keys.map { row($0.label, does: $0.summary) })
    }

    static var window: ShortcutSection {
        ShortcutSection(title: "Foveo Window", rows: [
            row("⌘1", does: "Captures"),
            row("⌘2", does: "AI Inbox"),
            row("⌘3", does: "Hands"),
            row("⌘F", does: "Search"),
            row("⌘N", does: "Capture & Pin"),
            row("⌘R", does: "Refresh the Inbox"),
            row("⌘L", does: "Open Foveo"),
            row("⌘,", does: "Settings"),
            row("⌘W", does: "Close window"),
            row("⌘/", "?", does: "These shortcuts"),
        ])
    }

    static var screenshot: ShortcutSection {
        ShortcutSection(title: "Screenshot Editor", rows: Tool.offered.map { row($0.key.uppercased(), does: $0.title) } + [
            row("1", "2", "3", does: "Line weight"),
            row("←↑↓→", does: "Nudge (⇧ for bigger steps)"),
            row("⌫", does: "Delete selection"),
            row("⌘Z", "⇧⌘Z", does: "Undo, redo"),
            row("⌘+", "⌘-", "⌘0", does: "Zoom in, out, fit"),
            row("⌘C", does: "Copy and close"),
            row("⌘↩", does: "Send to agent"),
            row("↩", does: "Done"),
            row("esc", does: "Deselect, then done"),
            row("⌘[", does: "Back"),
        ])
    }

    static var video: ShortcutSection {
        ShortcutSection(title: "Video Editor", rows: [
            row("Space", does: "Play or pause"),
            row("←", "→", does: "Previous or next keyframe"),
            row("⇧←", "⇧→", does: "Scrub 1s"),
            row("⌥←", "⌥→", does: "Scrub 0.1s"),
            row("P", does: "Pin"),
            row("R", does: "Redact"),
            row("F", does: "Add frame"),
            row("↩", does: "Edit the selected pin’s note"),
            row("⌫", does: "Delete pin or redaction"),
            row("⌘Z", "⇧⌘Z", does: "Undo, redo"),
            row("⌘+", "⌘-", "⌘0", does: "Zoom in, out, fit"),
            row("⌘C", does: "Copy keyframes and notes"),
            row("⌘↩", does: "Send to agent"),
            row("esc", "⌘[", does: "Deselect, then close"),
        ])
    }
}

struct KeyboardShortcutsView: View {
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Keyboard Shortcuts").font(.system(size: 17, weight: .semibold))
                Spacer()
                Button("Done", action: done).buttonStyle(StudioButton(ghost: true)).keyboardShortcut(.cancelAction)
            }
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 20) {
                    section(.global)
                    section(.window)
                }
                section(.screenshot)
                section(.video)
            }
        }
        .padding(22)
        .fixedSize()
        .foregroundStyle(FoveoTheme.ink)
        .background(MacChrome.window)
    }

    private func section(_ section: ShortcutSection) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(section.title, faint: true)
            ForEach(section.rows) { row in
                HStack(spacing: 12) {
                    Text(row.action).font(.system(size: 12.5)).foregroundStyle(FoveoTheme.secondary)
                    Spacer(minLength: 8)
                    HStack(spacing: 4) { ForEach(row.keys, id: \.self) { Keycap($0) } }
                }
                .frame(height: 19)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(width: 236, alignment: .leading)
    }
}
