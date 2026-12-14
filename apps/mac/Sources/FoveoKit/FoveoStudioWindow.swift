import AppKit
import SwiftUI

enum StudioPage: Equatable {
    case captures(LibraryFilter), inbox, settings
}

@MainActor @Observable
final class StudioState {
    private(set) var page = StudioPage.captures(.all)
    private(set) var editor: CanvasView?
    var query = ""
    var inboxFilter = StudioInbox.Filter.open
    var inboxQuery = ""
    var inboxSelectedID: String?
    private(set) var section: SettingsSection
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        section = defaults.string(forKey: DefaultsKey.settingsTab).map(SettingsSection.init(stored:)) ?? .connections
    }

    func selectSection(_ value: SettingsSection) {
        section = value
        defaults.set(value.rawValue, forKey: DefaultsKey.settingsTab)
    }

    func navigate(_ destination: StudioPage, section: SettingsSection? = nil) {
        guard finish() else { return }
        if destination != page {
            query = ""
            inboxQuery = ""
        }
        page = destination
        if let section { selectSection(section) }
    }

    func edit(_ shot: Shot, pin: Bool = true) {
        if let editor, editor.model.shot.url.standardizedFileURL == shot.url.standardizedFileURL {
            editor.commitText()
            if pin { editor.model.startPinning() }
            editor.window?.makeFirstResponder(editor)
            return
        }
        guard finish() else { return }
        guard let model = EditorWindowController.takeModel(for: shot) ?? EditorModel(shot: shot) else {
            Outside.alert(CocoaError(.fileReadCorruptFile))
            return
        }
        if pin { model.startPinning() }
        if page == .settings { page = .captures(.all) }
        let canvas = CanvasView(model: model)
        canvas.onDone = { [weak self] in self?.finish() }
        canvas.onCopy = { [weak self] in self?.finish(then: Actions.copy) }
        canvas.onSend = { [weak self] in Task { await self?.sendNow() } }
        editor = canvas
    }

    @discardableResult
    func completeSend() -> Bool {
        finish { ShotStore.shared.dismiss(url: $0.url) }
    }

    @discardableResult
    func sendNow(
        connect: (() throws -> BridgeClient)? = nil,
        readyLocal: (@MainActor () async throws -> BridgeClient)? = nil,
        store: LocalInboxStore? = nil,
        board: NSPasteboard? = nil
    ) async -> SendPopover.Session.Outcome? {
        guard let active = editor, !active.model.isSendingDirect, active.saveEdits() else { return nil }
        active.model.isSendingDirect = true
        defer { active.model.isSendingDirect = false }
        let result = await SendToAI.deliver(
            shots: [active.model.shot],
            connect: connect,
            readyLocal: readyLocal,
            store: store,
            board: board
        )
        switch result.outcome {
        case .sent:
            if editor === active {
                _ = completeSend()
            } else {
                ShotStore.shared.dismiss(url: active.model.shot.url)
            }
        case .copiedFallback, .failed:
            active.model.preparedSend = result.session
            active.model.sending = true
        }
        return result.outcome
    }

    @discardableResult
    func finish(then action: ((Shot) -> Void)? = nil) -> Bool {
        guard let editor else { return true }
        guard editor.saveEdits() else { return false }
        self.editor = nil
        if let action { ActivityLog.via("editor") { action(editor.model.shot) } }
        return true
    }
}

@MainActor
final class FoveoStudioWindow: NSWindowController, NSWindowDelegate {
    private(set) static var shared: FoveoStudioWindow?
    static let size = NSSize(width: 1120, height: 720)
    let state: StudioState

    static func show(_ page: StudioPage? = nil, section: SettingsSection? = nil) {
        guard Outside.allows(page == .settings ? "settings-window" : "library-window") else { return }
        let controller = shared ?? FoveoStudioWindow(state: StudioState(), index: .shared)
        shared = controller
        LibraryIndex.shared.start()
        if let page { controller.state.navigate(page, section: section) }
        NSApp.activate()
        controller.window?.makeKeyAndOrderFront(nil)
        ActivityLog.record(.libraryOpen, ["items": LibraryIndex.shared.items.count])
    }

    static func capture(_ key: HotKeys.Key) {
        CaptureController.shared.capture(key, excluding: shared?.window?.windowNumber)
    }

    static func edit(_ shot: Shot, pin: Bool = true) {
        guard Outside.allows("editor") else { return }
        show()
        shared?.state.edit(shot, pin: pin)
    }

    init(state: StudioState, index: LibraryIndex) {
        self.state = state
        let window = StudioNSWindow(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Foveo Studio"
        window.backgroundColor = FoveoTheme.background
        window.titlebarAppearsTransparent = true
        window.contentMinSize = NSSize(width: 900, height: 510)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        if !Outside.isInert { window.setFrameAutosaveName("FoveoStudio") }
        super.init(window: window)
        window.delegate = self
        let host = NSHostingView(rootView: StudioView(index: index, state: state))
        host.sizingOptions = []
        window.contentView = host
        if window.frame.origin == .zero { window.center() }
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowShouldClose(_ sender: NSWindow) -> Bool { state.finish() }

    func windowWillClose(_ notification: Notification) {
        // Release the inbox subscription and discard unsaved pairing fields.
        if Self.shared === self { Self.shared = nil }
    }
}

private final class StudioNSWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == KeyCode.escape,
           !(firstResponder is NSTextView), let editor = (windowController as? FoveoStudioWindow)?.state.editor,
           !editor.model.sending {
            editor.onDone()
            return
        }
        super.sendEvent(event)
    }
}

typealias LibraryWindowController = FoveoStudioWindow
