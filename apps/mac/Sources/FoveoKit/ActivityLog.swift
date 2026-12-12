import Foundation

/// A private diary of what you do in Foveo, so the parts you use can be polished and the parts you
/// don't can be questioned. Off unless you turn it on (Settings › General). One JSON line per event, in a
/// file on this Mac that's never sent anywhere. It records what happened and how (a key, a button, a
/// menu, a drag), never file names, window titles or anything read from a shot.
///
/// Summarise it with `scripts/activity.sh [days]`.
enum ActivityLog {
    /// Every event Foveo can record. The catalogue is written at launch, so the summary can list
    /// the features that were never used.
    enum Event: String, CaseIterable {
        // App
        case launch = "app.launch", quit = "app.quit", settingChanged = "settings.change"
        // Capturing
        case captureStart = "capture.start", captureDone = "capture.done", captureCancel = "capture.cancel"
        case nativeCapture = "capture.native", shotNew = "shot.new"
        // A card on the stack
        case sendToAI = "shot.send-to-ai"
        case copy = "shot.copy", drag = "shot.drag", edit = "shot.edit"
        case dismiss = "shot.dismiss", trash = "shot.trash", flatten = "shot.flatten"
        // The stack itself
        case copyAll = "stack.copy-all", clear = "stack.clear"
        case expand = "stack.expand", collapse = "stack.collapse", unshrink = "stack.unshrink", moveStack = "stack.move"
        case restore = "stack.restore"
        // Editor
        case editorUndo = "editor.undo", editorClose = "editor.close"
        // Library
        case libraryOpen = "library.open", libraryOpenItem = "library.open-item", libraryCopy = "library.copy"
        case libraryDrag = "library.drag", libraryAddToStack = "library.add-to-stack"
        case cleanup = "cleanup", largeFile = "library.large-file"
        // What the stack did by itself, recorded only for Foveo Dev's checks
        case shrink = "stack.shrink", tuck = "stack.tuck", frame = "stack.frame", panelClick = "panel.click"

        /// Not a feature you use: left out of the catalogue and only recorded while `diagnostics` is on.
        var isDiagnostic: Bool { [.shrink, .tuck, .frame, .panelClick].contains(self) }
    }

    /// Foveo Dev turns this on to see the stack's own moves next to what it pressed.
    nonisolated(unsafe) static var diagnostics = false

    /// Where it's kept. Plain text, one event per line, readable with any editor.
    static var fileURL: URL {
        if let testURL { return testURL }
        return AppIdentity.current.support.appendingPathComponent("activity.jsonl")
    }

    /// Tests point the log somewhere temporary and switch it on without touching settings.
    nonisolated(unsafe) static var testURL: URL?

    /// Past this size the log starts afresh (the old one is kept as activity.old.jsonl).
    static let maxBytes = 20 * 1024 * 1024

    private static let queue = DispatchQueue(label: AppIdentity.current.queueLabel("activity"), qos: .utility)

    /// How the action being recorded was started: "key", "menu", "drag"… Set around a call with `via`.
    nonisolated(unsafe) private static var trigger: String?

    /// Runs `body` with every event it records marked as coming from `how`.
    @discardableResult
    static func via<T>(_ how: String, _ body: () -> T) -> T {
        let outer = trigger
        trigger = how
        defer { trigger = outer }
        return body()
    }

    static func record(_ event: Event, _ details: [String: Any] = [:]) {
        guard !event.isDiagnostic || diagnostics else { return }
        guard testURL != nil || UserDefaults.standard.bool(forKey: DefaultsKey.activityLog) else { return }
        var line = details
        line["t"] = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime])
        line["e"] = event.rawValue
        if line["via"] == nil, let trigger { line["via"] = trigger }
        guard JSONSerialization.isValidJSONObject(line),
              let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]) else { return }
        queue.async { append(data + Data("\n".utf8)) }
    }

    /// The launch line carries the catalogue of events, so a summary can tell "never used" from "not logged".
    static func recordLaunch(version: String) {
        record(.launch, ["version": version, "catalogue": Event.allCases.filter { !$0.isDiagnostic }.map(\.rawValue)])
    }

    /// Waits for pending lines to be written, for quitting.
    static func flush() { queue.sync {} }

    private static func append(_ data: Data) {
        let url = fileURL
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let size = try? manager.attributesOfItem(atPath: url.path)[.size] as? Int, size > maxBytes {
                let old = url.deletingLastPathComponent().appendingPathComponent("activity.old.jsonl")
                try? manager.removeItem(at: old)
                try manager.moveItem(at: url, to: old)
            }
            if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            Log.app.error("activity.write-failed error=\(error.localizedDescription, privacy: .public)")
        }
    }
}
