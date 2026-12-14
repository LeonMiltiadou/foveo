import AppKit

/// Everything you can do with a card, from its buttons, the editor and the library.
@MainActor
enum Actions {
    static var store: ShotStore { .shared }

    static func copy(_ shot: Shot) {
        note(.copy, shot)
        guard Clipboard.write(shot: shot) else { return }
        Usage.used(shot.url, how: "copy")
        store.finish(shot, message: "Copied")
    }

    /// Every shot as files, oldest first (edits drawn in), ready to drop into a chat in order.
    static func copyAll(_ shots: [Shot]) {
        let ordered = shots.sorted { $0.created < $1.created }
        guard let exported = Export.urls(for: ordered.map(\.url)) else {
            ordered.first?.flashFailed("Couldn't prepare images")
            return
        }
        Clipboard.write(files: exported)
        ordered.forEach { Usage.used($0.url, how: "copy-all") }
        Log.actions.info("copy-all count=\(ordered.count)")
        ActivityLog.record(.copyAll, ["count": ordered.count])
        ordered.last?.flashDone("Copied \(ordered.count)")
    }

    /// Permanently apply the marks, retaining pin notes for future sends.
    static func flatten(_ shot: Shot) {
        note(.flatten, shot)
        guard let markup = shot.markup, let size = shot.pixelSize,
              let rendered = shot.renderedWithMarkup() else { return }
        let usage = Usage.read(shot.url)
        do {
            let saved = try markup.afterFlattening(imageSize: size)
            try ImageFile.overwrite(rendered, at: shot.url)
            Usage.write(usage, to: shot.url)
            guard shot.setMarkup(saved) else {
                shot.flashFailed("Couldn't update saved edits")
                return
            }
            shot.flashDone("Saved into image")
        } catch {
            Log.actions.error("flatten.failed file=\(shot.url.lastPathComponent, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            Outside.alert(error)
        }
    }

    /// Opens the editor for a still, the Video Review & Pin editor for a recording, and anything else
    /// (a GIF) in its default app.
    static func edit(_ shot: Shot) {
        note(.edit, shot)
        if shot.isVideo { return VideoEditorWindowController.open(shot) }
        guard shot.isStill else { return openInDefaultApp(shot) }
        EditorWindowController.open(shot)
    }

    /// QuickTime Player (or whatever opens it) for a recording; a secondary action beside Review.
    static func openInDefaultApp(_ shot: Shot) {
        guard Outside.allows("default-app") else { return }
        NSWorkspace.shared.open(shot.url)
    }

    static func reveal(_ shot: Shot) {
        guard Outside.allows("finder") else { return }
        NSWorkspace.shared.activateFileViewerSelecting([shot.url])
    }

    // MARK: Helpers

    /// Logs which action ran on which file, and notes it in the activity log (without the file name):
    /// what kind of shot, and how long after it was taken.
    private static func note(_ event: ActivityLog.Event, _ shot: Shot, _ details: [String: Any] = [:]) {
        Log.actions.info("\(event.rawValue, privacy: .public) file=\(shot.url.lastPathComponent, privacy: .public)")
        ActivityLog.record(event, details.merging(activityDetails(for: shot)) { mine, _ in mine })
    }

    /// What the activity log keeps about a shot: its kind, age in seconds, and a random tag that links
    /// its events together (so "copied 6 s after it was taken" can be worked out). Never its name.
    static func activityDetails(for shot: Shot) -> [String: Any] {
        ["kind": shot.isVideo ? "video" : shot.isGIF ? "gif" : "still", "age": Int(Date().timeIntervalSince(shot.created)),
         "shot": String(shot.id.uuidString.prefix(8))]
    }
}
