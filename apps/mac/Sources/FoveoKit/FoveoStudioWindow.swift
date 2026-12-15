import AppKit
import SwiftUI

/// Where the Foveo window is: Captures (with a filter), the AI Inbox, Hands, or one Settings tab.
enum StudioPage: Equatable {
    case captures(LibraryFilter), inbox, hands, settings(SettingsSection)

    /// The editor's Back button names the page it returns to.
    var title: String {
        switch self {
        case .captures: "Captures"
        case .inbox: "Inbox"
        case .hands: "Hands"
        case .settings: "Settings"
        }
    }

    var hasSearch: Bool {
        switch self {
        case .captures, .inbox: true
        case .hands, .settings: false
        }
    }
}

@MainActor @Observable
final class StudioState {
    private(set) var page = StudioPage.captures(.all)
    private(set) var editor: CanvasView?
    /// A screen recording open in the Video Review & Pin editor.
    private(set) var video: VideoEditorModel?
    var query = ""
    var inboxQuery = ""
    var inboxSelectedID: String?
    /// Counts up when ⌘F or ⌘R asks; the visible search field or the Inbox acts on the change.
    private(set) var searchFocusRequest = 0
    private(set) var inboxRefreshRequest = 0
    var capture: (HotKeys.Key) -> Void = { FoveoStudioWindow.capture($0) }

    /// The editor open in this window, for the View menu's zoom.
    var zoomTarget: (any ViewportZooming)? {
        if let video { return video }
        return editor?.model
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// The Settings tab ⌘, opens on: the last one you used.
    var settingsSection: SettingsSection {
        if case .settings(let section) = page { return section }
        return defaults.string(forKey: DefaultsKey.settingsTab).map(SettingsSection.init(stored:)) ?? .general
    }

    func navigate(_ destination: StudioPage) {
        guard finish() else { return }
        if destination != page {
            query = ""
            inboxQuery = ""
        }
        if case .settings(let section) = destination { defaults.set(section.rawValue, forKey: DefaultsKey.settingsTab) }
        page = destination
    }

    /// Runs one of the window's shortcuts. False when it has nothing to do here.
    @discardableResult
    func perform(_ command: StudioCommand) -> Bool {
        let inEditor = editor != nil || video != nil
        switch command {
        case .captures:
            // Already in Captures, you keep your filter and search.
            if case .captures = page { navigate(page) } else { navigate(.captures(.all)) }
        case .inbox: navigate(.inbox)
        case .hands: navigate(.hands)
        case .settings: navigate(.settings(settingsSection))
        case .search:
            guard !inEditor, page.hasSearch else { return false }
            searchFocusRequest += 1
        case .capture: capture(.pin)
        case .refresh:
            guard !inEditor, page == .inbox else { return false }
            inboxRefreshRequest += 1
        }
        return true
    }

    func edit(_ shot: Shot, pin: Bool = true) {
        if shot.isVideo { return review(shot) }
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
        let canvas = CanvasView(model: model)
        canvas.onDone = { [weak self] in self?.finish() }
        canvas.onCopy = { [weak self] in self?.finish(then: Actions.copy) }
        canvas.onFlatten = { [weak self] in self?.finish(then: Actions.flatten) }
        canvas.onSend = { [weak self] in Task { await self?.sendNow() } }
        editor = canvas
    }

    /// Opens a recording in the Video Review & Pin editor, taking over an open window's edits.
    func review(_ shot: Shot) {
        if let video, video.shot.url.standardizedFileURL == shot.url.standardizedFileURL { return }
        guard finish() else { return }
        let model = VideoEditorWindowController.takeModel(for: shot) ?? VideoEditorModel(shot: shot)
        model.attach()
        video = model
        Log.editor.info("video.open inline=true file=\(shot.url.lastPathComponent, privacy: .public)")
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
        if let video {
            video.voice.stop()
            guard video.saveOrWarn() else { return false }
            video.detach()
            self.video = nil
            if let action { ActivityLog.via("editor") { action(video.shot) } }
            return true
        }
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

    /// The page the last `show` asked for, so tests can follow a route while Foveo is inert.
    private(set) static var requested: StudioPage?

    static func show(_ page: StudioPage? = nil) {
        requested = page
        guard Outside.allows("library-window") else { return }
        let controller = shared ?? FoveoStudioWindow(state: StudioState(), index: .shared)
        shared = controller
        LibraryIndex.shared.start()
        if let page { controller.state.navigate(page) }
        DockPolicyController.shared.willShowWindow()
        NSApp.activate()
        controller.window?.makeKeyAndOrderFront(nil)
        ActivityLog.record(.libraryOpen, ["items": LibraryIndex.shared.items.count])
    }

    /// Settings live in this window: ⌘,, the menus, the Hub card and every Connections link come here.
    static func showSettings(_ section: SettingsSection? = nil) {
        let saved = shared?.state.settingsSection ?? StudioState().settingsSection
        show(.settings(section ?? saved))
    }

    static func showHands() { show(.hands) }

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
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = "Foveo"
        window.titleVisibility = .hidden
        window.backgroundColor = MacChrome.windowNS
        window.titlebarAppearsTransparent = true
        window.contentMinSize = NSSize(width: 900, height: 510)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        if !Outside.isInert { window.setFrameAutosaveName("FoveoStudio") }
        super.init(window: window)
        window.delegate = self
        window.state = state
        window.video = { [weak state] in state?.video }
        window.zoomTarget = { [weak state] in state?.zoomTarget }
        window.closeVideo = { [weak state] in state?.finish() }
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

private final class StudioNSWindow: VideoHostWindow {
    weak var state: StudioState?

    override func handleKey(_ event: NSEvent) -> Bool {
        if event.keyCode == KeyCode.escape, !typing, let editor = state?.editor, !editor.model.sending {
            editor.onDone()
            return true
        }
        return super.handleKey(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if attachedSheet == nil, let command = StudioCommand(event), state?.perform(command) == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}

typealias LibraryWindowController = FoveoStudioWindow
