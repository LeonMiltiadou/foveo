import AppKit
import SwiftUI

/// A file over 1 GB is easy to file away and then never see again. Launch scans the library off the main
/// thread and surfaces any un-dismissed files in a non-blocking banner inside Foveo Studio — never with a
/// modal alert or uninvited focus steal that could stall startup, the local hub, or Hands.
enum LargeFileNotice {
    /// 1 GB in the same 1,000-based units the size labels use.
    static let byteLimit: Int64 = 1_000_000_000

    struct Found: Equatable, Sendable {
        let url: URL
        let bytes: Int64
        let modified: Date?

        init(url: URL, bytes: Int64, modified: Date? = nil) {
            self.url = url
            self.bytes = bytes
            self.modified = modified
        }

        /// Stable identity for dismissal memory: same file path, size, and modification timestamp (microsecond precision).
        var fingerprint: String {
            let mtimeMicros = Int64(((modified?.timeIntervalSince1970 ?? 0) * 1_000_000).rounded())
            return "\(url.standardizedFileURL.path)|\(bytes)|\(mtimeMicros)"
        }
    }

    /// Regular files over `limit` anywhere under `root`, folders included. Hidden files and package contents stay out.
    nonisolated static func find(in root: URL, over limit: Int64 = byteLimit) -> [Found] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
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
            found.append(Found(url: url, bytes: Int64(bytes), modified: values.contentModificationDate))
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

    /// Looks through the library off the main thread, then updates the non-blocking Studio banner.
    @MainActor
    @discardableResult
    static func schedule(in root: URL, store: LargeFileNoticeStore? = nil) -> Task<Void, Never> {
        let target = store ?? .shared
        return Task.detached(priority: .utility) {
            let found = find(in: root)
            await MainActor.run { present(found, in: root, store: target) }
        }
    }

    /// Surfaces any un-dismissed large files in Foveo Studio without blocking `@MainActor` or stealing focus.
    @MainActor
    static func present(_ found: [Found], in root: URL, store: LargeFileNoticeStore? = nil) {
        (store ?? .shared).present(found, in: root)
    }
}

/// Holds the active non-blocking large-file notice for Foveo Studio and remembers dismissed file fingerprints
/// across launches so the same file is not flagged repeatedly while new >1 GB files still surface.
@MainActor @Observable
final class LargeFileNoticeStore {
    static let shared = LargeFileNoticeStore()

    private(set) var items: [LargeFileNotice.Found] = []
    private(set) var root: URL = Library.root
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isVisible: Bool { !items.isEmpty }

    var title: String {
        items.count == 1
            ? "A file over 1 GB is in your library"
            : "\(items.count) files over 1 GB are in your library"
    }

    var detailLines: [String] {
        LargeFileNotice.lines(for: items, in: root)
    }

    var summaryLine: String {
        guard let first = detailLines.first else { return "" }
        if items.count <= 1 { return first }
        return "\(first) · +\(items.count - 1) more"
    }

    func present(_ found: [LargeFileNotice.Found], in root: URL) {
        self.root = root
        guard !found.isEmpty else {
            items = []
            return
        }
        let dismissed = dismissedFingerprints()
        let visible = found.filter { !dismissed.contains($0.fingerprint) }
        let largestMB = Int((found.first?.bytes ?? 0) / 1_000_000)
        DiagnosticLog.notice("library", "large_file.detected", [
            "count": .int(found.count),
            "visibleCount": .int(visible.count),
            "largestMB": .int(largestMB),
        ])
        items = visible
        if !visible.isEmpty {
            ActivityLog.record(.largeFile, ["count": visible.count])
        }
    }

    func showInFinder() {
        guard !items.isEmpty, Outside.allows("finder") else { return }
        NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url))
    }

    func dismiss() {
        guard !items.isEmpty else { return }
        let count = items.count
        var dismissed = dismissedFingerprints()
        for item in items {
            dismissed.insert(item.fingerprint)
        }
        defaults.set(dismissed.sorted(), forKey: DefaultsKey.dismissedLargeFiles)
        items = []
        DiagnosticLog.info("library", "large_file.dismissed", ["count": .int(count)])
    }

    func resetForTests() {
        items = []
        defaults.removeObject(forKey: DefaultsKey.dismissedLargeFiles)
    }

    private func dismissedFingerprints() -> Set<String> {
        Set(defaults.stringArray(forKey: DefaultsKey.dismissedLargeFiles) ?? [])
    }
}

/// Non-blocking top banner inside Foveo Studio for large files found in the library.
struct LargeFileBanner: View {
    let store: LargeFileNoticeStore

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(FoveoTheme.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(store.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(FoveoTheme.ink)
                    .lineLimit(1)
                Text(store.summaryLine)
                    .font(.system(size: 11.5))
                    .foregroundStyle(FoveoTheme.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(store.detailLines.joined(separator: "\n"))
            Spacer(minLength: 8)
            Button("Show in Finder") { store.showInFinder() }
                .buttonStyle(StudioButton(small: true))
            Button("Dismiss") { store.dismiss() }
                .buttonStyle(StudioButton(small: true, ghost: true))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MacChrome.sidebar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(store.title)
    }
}
