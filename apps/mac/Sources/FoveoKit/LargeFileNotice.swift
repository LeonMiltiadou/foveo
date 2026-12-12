import AppKit

/// A file over 1 GB is easy to file away and then never see again. Launch shows every one,
/// including those already sitting in a folder.
enum LargeFileNotice {
    /// 1 GB in the same 1,000-based units the size labels use.
    static let byteLimit: Int64 = 1_000_000_000

    struct Found: Equatable {
        let url: URL
        let bytes: Int64
    }

    /// Regular files over `limit` anywhere under `root`, folders included. Hidden files and package contents stay out.
    nonisolated static func find(in root: URL, over limit: Int64 = byteLimit) -> [Found] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            Log.library.error("large-file.list-failed path=\(root.path, privacy: .public)")
            return []
        }
        var found: [Found] = []
        for case let url as URL in walker {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let bytes = values.fileSize, Int64(bytes) > limit else { continue }
            found.append(Found(url: url, bytes: Int64(bytes)))
        }
        return found.sorted { $0.bytes > $1.bytes }
    }

    /// Where a file sits, for the launch notice: a folder path, or the top of the library.
    nonisolated static func place(of url: URL, in root: URL) -> String {
        LibraryIndex.folderPath(of: url, in: root) ?? "the top of the library"
    }

    nonisolated static func lines(for found: [Found], in root: URL) -> [String] {
        found.map { item in
            let size = ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file)
            return "\(item.url.lastPathComponent) · \(size) · \(place(of: item.url, in: root))"
        }
    }

    /// Looks through the library off the main thread, then shows what it found. Nothing on screen when there is none.
    @MainActor
    static func schedule(in root: URL) {
        Task.detached(priority: .utility) {
            let found = find(in: root)
            await MainActor.run { present(found, in: root) }
        }
    }

    @MainActor
    static func present(_ found: [Found], in root: URL) {
        guard !found.isEmpty, Outside.allows("large-file-notice") else { return }
        Log.library.notice("large-file.shown count=\(found.count)")
        ActivityLog.record(.largeFile, ["count": found.count])
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = found.count == 1
            ? "A file over 1 GB is in your library"
            : "\(found.count) files over 1 GB are in your library"
        alert.informativeText = lines(for: found, in: root).joined(separator: "\n")
        alert.addButton(withTitle: "Show in Finder")
        alert.addButton(withTitle: "OK")
        guard alert.runModal() == .alertFirstButtonReturn, Outside.allows("finder") else { return }
        NSWorkspace.shared.activateFileViewerSelecting(found.map(\.url))
    }
}
