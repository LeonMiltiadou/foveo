import AppKit
import SwiftUI

/// The Video Review & Pin editor in its own window, one per recording. Edits are saved to the hidden
/// sidecar when the window closes. Inside a focused Foveo window it opens inline instead.
@MainActor
final class VideoEditorWindowController: NSWindowController, NSWindowDelegate {
    private static var openEditors: [String: VideoEditorWindowController] = [:]
    private static func key(_ shot: Shot) -> String { shot.url.standardizedFileURL.path }

    let model: VideoEditorModel
    /// The app you were in when the editor opened; Send and Done take you back to it.
    var returnTo: NSRunningApplication?
    private var closedHow = "done"

    static func open(_ shot: Shot) {
        guard Outside.allows("editor") else { return }
        if let studio = FoveoStudioWindow.shared,
           (NSApp.isActive && studio.window?.isKeyWindow == true) || studio.state.video.map({ $0.shot.url == shot.url }) == true {
            FoveoStudioWindow.edit(shot)
            return
        }
        if let existing = openEditors[key(shot)] {
            DockPolicyController.shared.willShowWindow(); NSApp.activate()
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = VideoEditorWindowController(model: VideoEditorModel(shot: shot))
        openEditors[key(shot)] = controller
        let front = NSWorkspace.shared.frontmostApplication
        controller.returnTo = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        DockPolicyController.shared.willShowWindow(); NSApp.activate()
        controller.window?.center()
        controller.showWindow(nil)
        Log.editor.info("video.open file=\(shot.url.lastPathComponent, privacy: .public)")
    }

    /// Moves an open window's editor into Foveo's window, unsaved edits and all.
    static func takeModel(for shot: Shot) -> VideoEditorModel? {
        guard let editor = openEditors[key(shot)] else { return nil }
        editor.handOff = true
        editor.returnTo = nil
        editor.window?.close()
        return editor.model
    }

    private var handOff = false

    init(model: VideoEditorModel) {
        self.model = model
        let screen = NSScreen.mainVisibleFrame
        let window = VideoHostWindow(
            contentRect: CGRect(x: 0, y: 0, width: min(1240, screen.width * 0.88), height: min(800, screen.height * 0.88)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        window.title = model.title
        window.backgroundColor = MacChrome.windowNS
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = CGSize(width: 860, height: 560)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        super.init(window: window)
        shouldCascadeWindows = false
        window.delegate = self
        model.attach()
        window.video = { [weak model] in model }
        window.zoomTarget = { [weak model] in model }
        window.closeVideo = { [weak window] in window?.performClose(nil) }
        let host = NSHostingView(rootView: VideoEditorView(
            model: model,
            done: { [weak self] in self?.window?.performClose(nil) },
            sent: { [weak self] in self?.completeSend() }
        ))
        window.contentView = host
        // Otherwise AppKit hands the keyboard to the first note field, and the shortcuts type into it.
        window.initialFirstResponder = host
    }

    required init?(coder: NSCoder) { fatalError() }

    func windowShouldClose(_ sender: NSWindow) -> Bool { handOff || saveOrWarn() }

    func windowWillClose(_ notification: Notification) {
        ActivityLog.record(.editorClose, ["how": closedHow, "kind": "video", "frames": model.sentFrames.count,
                                          "pins": model.edits.pins.count, "redactions": model.edits.redactions.count,
                                          "voice": !model.edits.voice.isEmpty])
        Self.openEditors[Self.key(model.shot)] = nil
        if !handOff { model.detach() }
        if let app = returnTo, !NSApp.windows.contains(where: { $0 !== window && $0.isVisible && $0.canBecomeMain }) {
            DispatchQueue.main.async { app.activate() }
        }
    }

    func completeSend() {
        closedHow = "send"
        guard saveOrWarn() else { return }
        ShotStore.shared.dismiss(url: model.shot.url)
        window?.close()
    }

    private func saveOrWarn() -> Bool {
        model.voice.stop()
        return model.saveOrWarn()
    }
}

extension VideoEditorModel {
    /// Saves, or explains why it couldn't and keeps the editor open.
    func saveOrWarn() -> Bool {
        guard !save() else { return true }
        guard Outside.allows("save-alert") else { return false }
        let alert = NSAlert()
        alert.messageText = "Couldn't save your edits"
        alert.informativeText = "Check that you can write to the recording's folder, then try again. Your edits are still open here."
        alert.runModal()
        return false
    }
}
