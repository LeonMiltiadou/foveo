import AppKit
import SwiftUI

/// One editor window per screenshot. Edits are saved to the sidecar whenever the window closes.
@MainActor
final class EditorWindowController: NSWindowController, NSWindowDelegate {
    /// One editor per file (not per card), so the same shot opened from the stack and the library can't end
    /// up in two editors overwriting each other's edits.
    private static var openEditors: [String: EditorWindowController] = [:]
    private static func key(_ shot: Shot) -> String { shot.url.standardizedFileURL.path }

    /// How the editor was left, for the activity log: copy, flatten, or done (Done, ✕, Esc).
    private var closedHow = "done"

    /// The app you were in when the editor opened; Copy, Send and Done take you back to it.
    var returnTo: NSRunningApplication?
    var activateReturnApp: (NSRunningApplication) -> Void = { $0.activate() }

    let model: EditorModel
    let canvas: CanvasView

    /// What happens to the shot once the editor has saved and closed.
    private enum AfterClose: String {
        case copy, flatten, send
    }

    static func currentModel(for shot: Shot) -> EditorModel? {
        if let canvas = FoveoStudioWindow.shared?.state.editor, key(canvas.model.shot) == key(shot) {
            canvas.commitText()
            return canvas.model
        }
        guard let editor = openEditors[key(shot)] else { return nil }
        editor.canvas.commitText()
        return editor.model
    }

    // Move a quick editor into Studio with its undo stack and unsaved notes intact.
    static func takeModel(for shot: Shot) -> EditorModel? {
        guard let editor = openEditors[key(shot)] else { return nil }
        editor.canvas.commitText()
        editor.returnTo = nil
        editor.window?.close()
        return editor.model
    }

    static func open(_ shot: Shot, pin: Bool = false) {
        guard Outside.allows("editor") else { return }
        if let studio = FoveoStudioWindow.shared,
           (NSApp.isActive && studio.window?.isKeyWindow == true) || studio.state.editor.map({ key($0.model.shot) == key(shot) }) == true {
            FoveoStudioWindow.edit(shot, pin: pin)
            return
        }
        if let existing = openEditors[key(shot)] {
            if pin {
                existing.canvas.commitText()
                existing.model.startPinning()
                existing.window?.makeFirstResponder(existing.canvas)
            }
            Log.editor.debug("open.existing file=\(shot.url.lastPathComponent, privacy: .public)")
            DockPolicyController.shared.willShowWindow(); NSApp.activate()
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        guard let model = EditorModel(shot: shot) else {
            Log.editor.error("open.failed file=\(shot.url.lastPathComponent, privacy: .public)")
            return
        }
        Log.editor.info("open file=\(shot.url.lastPathComponent, privacy: .public) items=\(model.markup.items.count)")
        if pin { model.startPinning() }
        let controller = EditorWindowController(model: model)
        openEditors[key(shot)] = controller
        let front = NSWorkspace.shared.frontmostApplication
        controller.returnTo = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        DockPolicyController.shared.willShowWindow(); NSApp.activate()
        controller.window?.center()
        controller.showWindow(nil)
        controller.window?.makeFirstResponder(controller.canvas)
    }

    init(model: EditorModel) {
        self.model = model
        self.canvas = CanvasView(model: model)

        let screen = NSScreen.mainVisibleFrame
        let points = CGSize(width: model.imageSize.width / model.pixelScale, height: model.imageSize.height / model.pixelScale)
        let width = min(max(points.width + 328, 1100), screen.width * 0.85)
        let height = min(max(points.height + 130, 560), screen.height * 0.85)

        let window = FoveoWindow(
            contentRect: CGRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = model.shot.url.deletingPathExtension().lastPathComponent
        window.subtitle = "\(model.base.width) × \(model.base.height)"
        window.backgroundColor = MacChrome.windowNS
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = CGSize(width: 700, height: 420)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        shouldCascadeWindows = false

        window.delegate = self
        window.zoomTarget = { [weak model] in model }
        canvas.onCopy = { [weak self] in self?.saveCloseThen(.copy) }
        canvas.onSend = { [weak self] in Task { await self?.sendNow() } }
        canvas.onDone = { [weak self] in self?.window?.performClose(nil) }
        canvas.onFlatten = { [weak self] in self?.saveCloseThen(.flatten) }
        window.contentView = NSHostingView(rootView: EditorView(
            model: model, canvas: canvas,
            copy: { [weak self] in self?.saveCloseThen(.copy) },
            done: { [weak self] in self?.window?.performClose(nil) },
            sent: { [weak self] in self?.completeSend() }
        ))
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowShouldClose(_ sender: NSWindow) -> Bool { canvas.saveEdits() }

    func windowWillClose(_ notification: Notification) {
        let tools = Dictionary(grouping: model.markup.items, by: \.tool.rawValue).mapValues(\.count)
        ActivityLog.record(.editorClose, ["how": closedHow, "tools": tools, "beautify": model.markup.beautify.enabled,
                                          "kind": "still", "age": Int(Date().timeIntervalSince(model.shot.created))])
        Log.editor.info("close file=\(self.model.shot.url.lastPathComponent, privacy: .public)")
        EditorWindowController.openEditors[EditorWindowController.key(model.shot)] = nil
        // Back to where you were, unless another Foveo window (the library, say) is what you're using.
        if let app = returnTo, !NSApp.windows.contains(where: { $0 !== window && $0.isVisible && $0.canBecomeMain }) {
            let activate = activateReturnApp
            DispatchQueue.main.async { activate(app) }
        }
    }

    func completeSend() {
        closedHow = AfterClose.send.rawValue
        guard canvas.saveEdits() else { return }
        let shot = model.shot
        ShotStore.shared.dismiss(url: shot.url)
        window?.close()
        Log.editor.info("send file=\(shot.url.lastPathComponent, privacy: .public)")
    }

    @discardableResult
    func sendNow(
        connect: (() throws -> BridgeClient)? = nil,
        readyLocal: (@MainActor () async throws -> BridgeClient)? = nil,
        store: LocalInboxStore? = nil,
        board: NSPasteboard? = nil
    ) async -> SendPopover.Session.Outcome? {
        guard !model.isSendingDirect, canvas.saveEdits() else { return nil }
        model.isSendingDirect = true
        defer { model.isSendingDirect = false }
        let result = await SendToAI.deliver(
            shots: [model.shot],
            connect: connect,
            readyLocal: readyLocal,
            store: store,
            board: board
        )
        switch result.outcome {
        case .sent(let receipt):
            completeSend()
            SendHUD.show(batchId: receipt.batchId)
        case .copiedFallback, .failed:
            model.preparedSend = result.session
            model.sending = true
        }
        return result.outcome
    }

    private func saveCloseThen(_ next: AfterClose) {
        closedHow = next.rawValue
        guard canvas.saveEdits() else { return }
        let shot = model.shot
        window?.close()
        Log.editor.info("\(next.rawValue, privacy: .public) file=\(shot.url.lastPathComponent, privacy: .public)")
        switch next {
        case .copy: ActivityLog.via("editor") { Actions.copy(shot) }
        case .flatten: ActivityLog.via("editor") { Actions.flatten(shot) }
        case .send: ShotStore.shared.dismiss(url: shot.url)
        }
    }
}

extension CanvasView {
    func saveEdits() -> Bool {
        commitText()
        guard model.markup != (model.shot.markup ?? Markup()) else { return true }
        Log.editor.info("save file=\(self.model.shot.url.lastPathComponent, privacy: .public) items=\(self.model.markup.items.count) beautify=\(self.model.markup.beautify.enabled)")
        guard model.shot.setMarkup(model.markup) else {
            guard Outside.allows("save-alert") else { return false }
            let alert = NSAlert()
            alert.messageText = "Couldn't save your edits"
            alert.informativeText = "Check that you can write to the image's folder, then try again. Your edits are still open here."
            alert.runModal()
            return false
        }
        if !Outside.isInert { LibraryIndex.shared.scheduleRescan() }
        // Another card for the same file (opened from the library vs the stack) picks up the new edits.
        ShotStore.shared.shots.filter { $0 !== model.shot && $0.url == model.shot.url }.forEach { $0.refreshIfModified() }
        return true
    }
}
