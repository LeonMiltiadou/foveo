import AppKit

/// Where screenshots live.
///
///     ~/Pictures/Stackling/
///         new captures land here (the inbox), cleared once you're done with them (see `Cleanup`)
///         <your folders>/    anything already filed is left alone
@MainActor
enum Library {
    nonisolated static var root: URL { AppIdentity.current.libraryRoot }

    /// First launch of a version with a library: screenshots stop landing on the Desktop.
    /// Only moves the save location if it was still the macOS default.
    static func adoptIfOnDesktop() {
        guard !AppSettings.libraryAdopted else { return }
        AppSettings.libraryAdopted = true
        guard ScreenshotPrefs.screenshotFolder.standardizedFileURL == ScreenshotPrefs.desktop.standardizedFileURL else {
            Log.library.notice("adopt.skipped reason=custom-save-folder")
            return
        }
        ScreenshotPrefs.setScreenshotFolder(root)
        Log.library.notice("adopt path=\(root.path, privacy: .public)")
    }

    // MARK: Moving files

    /// Moves a file and its sidecar into `folder`, picking a free name. Returns where it ended up.
    static func move(_ url: URL, into folder: URL) throws -> URL {
        let dest = CaptureFile.freeURL(for: url.lastPathComponent, in: folder)
        try move(url, to: dest)
        return dest
    }

    /// A failed move must leave the image and its edits together.
    static func move(_ url: URL, to dest: URL) throws {
        // Also adopts legacy edits before moving the image away from them.
        Markup.adoptLegacySidecar(for: url)
        guard !Markup.hasEdits(dest) else { throw CocoaError(.fileWriteFileExists) }
        try FileManager.default.moveItem(at: url, to: dest)
        let currentSidecar = Markup.sidecarURL(for: url)
        let sidecar = FileManager.default.fileExists(atPath: currentSidecar.path) ? currentSidecar : Markup.legacySidecarURL(for: url)
        guard FileManager.default.fileExists(atPath: sidecar.path) else { return }
        do {
            try FileManager.default.moveItem(at: sidecar, to: Markup.sidecarURL(for: dest))
        } catch {
            Log.library.error("sidecar.move-failed file=\(url.lastPathComponent, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            do { try FileManager.default.moveItem(at: dest, to: url) }
            catch { Log.library.error("move.rollback-failed file=\(url.lastPathComponent, privacy: .public) error=\(error.localizedDescription, privacy: .public)") }
            throw error
        }
    }

    /// Removes a file's edits once the file itself has gone to the Trash.
    static func deleteSidecar(of url: URL) {
        let sidecar = Markup.sidecarURL(for: url)
        guard FileManager.default.fileExists(atPath: sidecar.path) else { return }
        do {
            try FileManager.default.removeItem(at: sidecar)
        } catch {
            Log.library.error("sidecar.delete-failed file=\(url.lastPathComponent, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Tidy-up

    /// Captures sitting loose in the inbox (not in a folder).
    static func looseCaptures(in folder: URL) -> [(url: URL, created: Date)] {
        let keys: [URLResourceKey] = [.creationDateKey, .isRegularFileKey]
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        } catch {
            Log.library.error("list.failed path=\(folder.path, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            return []
        }
        return items.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, CaptureFile.isCapture(url) else { return nil }
            return (url, v.creationDate ?? .distantPast)
        }
    }

    /// Sends one loose capture to the Trash.
    static func tidyAway(_ item: (url: URL, created: Date)) throws {
        try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
        deleteSidecar(of: item.url)
    }

    // MARK: Desktop

    /// Offers to move every screenshot off the Desktop into the library.
    static func offerToClearDesktop(store: ShotStore) {
        guard Outside.allows("clear-desktop-prompt") else { return }
        let loose = looseCaptures(in: ScreenshotPrefs.desktop)
        NSApp.activate()
        let alert = NSAlert()
        guard !loose.isEmpty else {
            Log.library.info("clear-desktop count=0")
            alert.messageText = "No screenshots on your Desktop"
            alert.informativeText = "Nothing to move."
            alert.runModal()
            return
        }
        let dest = root.appendingPathComponent("From Desktop", isDirectory: true)
        alert.messageText = "Move \(loose.count) screenshot\(loose.count == 1 ? "" : "s") off your Desktop?"
        alert.informativeText = "They'll go into Pictures › Stackling › From Desktop. Only screenshots and screen recordings move, nothing else."
        alert.addButton(withTitle: "Move \(loose.count)")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else {
            Log.library.info("clear-desktop.cancelled count=\(loose.count)")
            return
        }
        do {
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        } catch {
            Log.library.error("clear-desktop.folder-failed path=\(dest.path, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
        var moved: [URL: URL] = [:]
        for item in loose {
            do {
                moved[item.url.standardizedFileURL] = try move(item.url, into: dest)
            } catch {
                Log.library.error("clear-desktop.move-failed file=\(item.url.lastPathComponent, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            }
        }
        Log.library.info("clear-desktop count=\(moved.count) failed=\(loose.count - moved.count)")
        store.relocate(moved)
        guard Outside.allows("finder") else { return }
        NSWorkspace.shared.activateFileViewerSelecting([dest])
    }
}
