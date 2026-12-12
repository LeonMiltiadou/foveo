import AppKit
import os

/// Naming and tagging capture files, and where Stackling keeps its own working files.
enum CaptureFile {
    enum Kind: String {
        case screenshot = "Screenshot"
        case recording = "Screen Recording"
    }

    /// The same names macOS uses: "Screenshot 2026-09-25 at 11.52.22.png", made unique if needed.
    static func newURL(_ kind: Kind, ext: String, in folder: URL = ScreenshotPrefs.screenshotFolder, at date: Date = Date()) -> URL {
        freeURL(for: "\(kind.rawValue) \(stampFormatter.string(from: date)).\(ext)", in: folder)
    }

    /// `name` in `folder`, or "name (2).ext", "name (3).ext"… if that's taken.
    static func freeURL(for name: String, in folder: URL) -> URL {
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }()

    // MARK: Screen capture tag

    /// Spotlight's "this is a screenshot" flag, which macOS sets on its own captures.
    static let tagName = "com.apple.metadata:kMDItemIsScreenCapture"
    static let namePrefixes = ["Screenshot", "Screen Recording", "Screen Shot", "Pasted Image"]

    /// True once the file can be read in full: a picture decodes completely. macOS moves finished recordings
    /// into place in one step, so a video that's there and readable is done.
    static func isComplete(_ url: URL) -> Bool {
        if ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased()) {
            return FileManager.default.isReadableFile(atPath: url.path)
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetStatus(source) == .statusComplete && CGImageSourceGetCount(source) > 0
    }

    /// A screenshot or screen recording, by macOS's tag or, failing that, its name.
    static func isCapture(_ url: URL) -> Bool {
        if getxattr(url.path, tagName, nil, 0, 0, 0) >= 0 { return true }
        let name = url.lastPathComponent
        return namePrefixes.contains { name.hasPrefix($0) }
    }

    /// Captures Stackling wrote itself this session, so the folder watcher can tell them from the Mac's own.
    /// Written from background saves and read on the main thread, hence the lock.
    private static let madeHere = OSAllocatedUnfairLock(initialState: Set<String>())

    static func noteMadeHere(_ url: URL) { _ = madeHere.withLock { $0.insert(url.standardizedFileURL.path) } }
    static func wasMadeHere(_ url: URL) -> Bool { madeHere.withLock { $0.contains(url.standardizedFileURL.path) } }

    /// Tags a file Stackling made the way macOS tags its own captures, so tidying and Spotlight treat it the same.
    static func markAsCapture(_ url: URL) {
        noteMadeHere(url)
        let result = tagValue.withUnsafeBytes { setxattr(url.path, tagName, $0.baseAddress, tagValue.count, 0, 0) }
        if result != 0 {
            Log.library.error("tag.failed file=\(url.lastPathComponent, privacy: .public) errno=\(errno)")
        }
    }

    private static let tagValue = (try? PropertyListSerialization.data(fromPropertyList: true, format: .binary, options: 0)) ?? Data()
}

/// Who this copy of Stackling is: the real app, or Stackling Dev, a hidden copy that tests itself.
/// Every name Stackling leaves on the Mac comes from here, so Dev never shares settings, logs, the
/// Keychain item, the usage notes on your files, the clipboard or the save folder with the real app.
struct AppIdentity: Sendable {
    static let realBundleID = "io.github.leonmiltiadou.stackling"
    static let devBundleID = realBundleID + ".dev"

    /// Read once, from the running bundle. Anything but the Dev bundle (a bare build, the tests) is the real app.
    static let current = AppIdentity(bundleID: Bundle.main.bundleIdentifier)

    let bundleID: String
    var isDev: Bool { bundleID == Self.devBundleID }

    init(bundleID: String?) {
        self.bundleID = bundleID == Self.devBundleID ? Self.devBundleID : Self.realBundleID
    }

    var logSubsystem: String { bundleID }
    var keychainService: String { bundleID + ".typesafe" }
    /// The extended attribute with each file's `UsageNote`. Dev's own, so it can't change what Cleanup clears.
    var usageAttribute: String { bundleID + ".usage" }
    func queueLabel(_ name: String) -> String { "\(bundleID).\(name)" }
    /// Dev copies and pastes on a private pasteboard; the real app uses the clipboard.
    var pasteboardName: String? { isDev ? bundleID + ".pasteboard" : nil }

    /// ~/Library/Application Support/<bundle id>: settings files, the activity log and, for Dev, its library.
    var support: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent(bundleID, isDirectory: true)
    }

    /// Where captures are saved and filed. Dev keeps its own inside its support folder, never ~/Pictures.
    var libraryRoot: URL {
        isDev ? support.appendingPathComponent("Library", isDirectory: true)
            : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Stackling", isDirectory: true)
    }
}

/// Stackling's own working folders under ~/Library/Caches.
enum AppPaths {
    static var bundleID: String { AppIdentity.current.bundleID }

    static var cache: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(bundleID, isDirectory: true)
    }

    /// Flattened images made for one shot. Created on demand.
    static func exports(for id: UUID) -> URL { folder(cache.appendingPathComponent("exports/\(id.uuidString)", isDirectory: true)) }

    private static func folder(_ url: URL) -> URL {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            Log.app.error("cache-folder.failed path=\(url.path, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
        return url
    }
}

extension URL {
    /// Read fresh every time: URL caches resource values, and a stale date would hide a changed file.
    var modificationDate: Date? {
        var fresh = self
        fresh.removeAllCachedResourceValues()
        return (try? fresh.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
    var creationDate: Date? { (try? resourceValues(forKeys: [.creationDateKey]))?.creationDate }

    /// Logical size in bytes, or nil if the file can't be read.
    var fileByteCount: Int64? {
        guard let bytes = (try? resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return nil }
        return Int64(bytes)
    }

    /// "3.4 MB", or nil if the file can't be read.
    var formattedFileSize: String? {
        guard let bytes = fileByteCount else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// "0:07", "12:34".
func formatDuration(_ seconds: Double) -> String {
    let s = max(0, Int(seconds))
    return String(format: "%d:%02d", s / 60, s % 60)
}
