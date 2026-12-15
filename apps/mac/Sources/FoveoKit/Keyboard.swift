import AppKit

/// A Foveo window: `?` shows the keyboard shortcuts, unless you're typing.
class FoveoWindow: NSWindow {
    /// A text field or note has the keyboard, so plain keys are text.
    var typing: Bool { firstResponder is NSText }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey(event) { return }
        super.sendEvent(event)
    }

    /// The editor in this window, so the View menu's zoom works wherever the keyboard is (a note field in the
    /// sidebar, say). The screenshot canvas and this window answer the same actions; nearest first.
    var zoomTarget: () -> (any ViewportZooming)? = { nil }

    private static let zoomActions: Set<Selector> = [
        #selector(ZoomActions.zoomIn(_:)), #selector(ZoomActions.zoomOut(_:)),
        #selector(ZoomActions.zoomToFit(_:)), #selector(ZoomActions.zoomActualSize(_:)),
    ]

    @objc func zoomIn(_ sender: Any?) { zoomTarget()?.zoomIn() }
    @objc func zoomOut(_ sender: Any?) { zoomTarget()?.zoomOut() }
    @objc func zoomToFit(_ sender: Any?) { zoomTarget()?.zoomToFit() }
    @objc func zoomActualSize(_ sender: Any?) { zoomTarget()?.zoomActualSize() }

    override func responds(to selector: Selector!) -> Bool {
        if let selector, Self.zoomActions.contains(selector) {
            return MainActor.assumeIsolated { zoomTarget() != nil }
        }
        return super.responds(to: selector)
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let zoom = zoomTarget() else { return super.validateMenuItem(item) }
        switch item.action {
        case #selector(ZoomActions.zoomIn(_:)): return zoom.canZoomIn
        case #selector(ZoomActions.zoomOut(_:)): return zoom.canZoomOut
        case #selector(ZoomActions.zoomToFit(_:)): return zoom.canZoomToFit
        case #selector(ZoomActions.zoomActualSize(_:)): return zoom.canZoomActualSize
        default: return super.validateMenuItem(item)
        }
    }

    /// True when the window used the key itself.
    func handleKey(_ event: NSEvent) -> Bool {
        guard !typing, event.characters == "?",
              event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        KeyboardShortcuts.shared.toggle(over: self)
        return true
    }
}

/// A window that can hold the Video Review & Pin editor: its keys, and the Edit menu's Undo, Redo, Copy
/// and Delete. Handled here rather than by SwiftUI focus, so they work wherever you last clicked and never
/// fire while you're typing a note.
class VideoHostWindow: FoveoWindow {
    /// The recording open in this window, if any.
    var video: () -> VideoEditorModel? = { nil }
    var closeVideo: () -> Void = {}

    /// The recording while the Edit menu means it: not while typing, or while the send popover is up.
    private var editedVideo: VideoEditorModel? {
        guard !typing, let video = video(), !video.sending else { return nil }
        return video
    }

    override func handleKey(_ event: NSEvent) -> Bool {
        guard let video = video(), !video.sending else { return super.handleKey(event) }
        if typing {
            // Esc leaves the note. Every other key is yours to type.
            guard event.keyCode == KeyCode.escape, (firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
            makeFirstResponder(nil)
            return true
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard flags.isDisjoint(with: [.command, .control]) else { return false }
        switch event.keyCode {
        case KeyCode.escape:
            if !video.deselect() { closeVideo() }
        case KeyCode.space:
            if !event.isARepeat { video.togglePlay() }
        case KeyCode.left, KeyCode.right:
            let direction = event.keyCode == KeyCode.left ? -1 : 1
            if flags.contains(.shift) { video.step(Double(direction)) }
            else if flags.contains(.option) { video.step(Double(direction) * 0.1) }
            else { video.jumpFrame(direction) }
        case KeyCode.delete, KeyCode.forwardDelete:
            video.deleteSelection()
        case KeyCode.returnKey, KeyCode.enter:
            guard let pin = video.edits.pins.first(where: { $0.id == video.selection }) else { return false }
            video.focusPin = pin.id
        default:
            guard !flags.contains(.option) else { return false }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "p": video.tool = .pin
            case "r": video.tool = .redact
            case "f": if !event.isARepeat { video.addFrame() }
            default: return super.handleKey(event)
            }
        }
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘[ lets go of the note or selection first, then goes back.
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           event.charactersIgnoringModifiers == "[", let video = video(), !video.sending {
            if typing { makeFirstResponder(nil) }
            else if !video.deselect() { closeVideo() }
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    // MARK: Edit menu

    // Anything nearer the keyboard (a note field, the screenshot canvas) answers these first. A window
    // normally undoes for whatever has the keyboard, which the else branches keep doing.
    @objc func undo(_ sender: Any?) {
        if let video = editedVideo { video.undo() } else { firstResponder?.undoManager?.undo() }
    }

    @objc func redo(_ sender: Any?) {
        if let video = editedVideo { video.redo() } else { firstResponder?.undoManager?.redo() }
    }

    @objc func copy(_ sender: Any?) {
        guard let video = editedVideo else { return }
        Task { _ = await video.copy() }
    }

    @objc func delete(_ sender: Any?) { editedVideo?.deleteSelection() }

    override func responds(to selector: Selector!) -> Bool {
        if selector == #selector(copy(_:)) || selector == #selector(delete(_:)) {
            return MainActor.assumeIsolated { editedVideo != nil }
        }
        return super.responds(to: selector)
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let video = editedVideo else { return super.validateMenuItem(item) }
        switch item.action {
        case #selector(undo(_:)):
            item.title = "Undo"
            return video.canUndo
        case #selector(redo(_:)):
            item.title = "Redo"
            return video.canRedo
        case #selector(delete(_:)): return video.selection != nil
        case #selector(copy(_:)): return true
        default: return super.validateMenuItem(item)
        }
    }
}

/// The Foveo window's own shortcuts.
enum StudioCommand: String, CaseIterable {
    case captures = "1", inbox = "2", hands = "3", settings = ",", search = "f", capture = "n", refresh = "r"

    init?(_ event: NSEvent) {
        guard event.type == .keyDown,
              event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return nil }
        self.init(rawValue: key)
    }
}
