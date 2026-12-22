import AppKit
import CoreServices

/// Thin FSEvents wrapper for one folder.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: () -> Void

    /// How long FSEvents may gather changes before telling us.
    private static let latency: CFTimeInterval = 0.1

    init(url: URL, onChange: @escaping () -> Void) {
        self.onChange = onChange
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue().onChange()
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [url.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), Self.latency, flags
        ) else {
            Log.library.error("watch.stream-failed path=\(url.path, privacy: .public)")
            return
        }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}

/// Watches the folder macOS saves screenshots into and feeds new ones to the stack.
/// This is what lets the native ⌘⇧3 / ⌘⇧4 / ⌘⇧5 keep working exactly as before.
@MainActor
final class ScreenshotWatcher {
    struct Item: Sendable {
        let url: URL
        let created: Date
        let modified: Date
    }

    private let store: ShotStore
    private let folderProvider: @MainActor () -> URL
    private let listDirectory: @Sendable (URL) -> [Item]
    /// Off-main concurrent queue so a folder blocked on a macOS TCC prompt never stalls launch,
    /// the main run loop, Swift's cooperative pool, or a later switch to another folder.
    private let listQueue = DispatchQueue(
        label: AppIdentity.current.queueLabel("watcher"),
        qos: .utility,
        attributes: .concurrent
    )
    private(set) var folder: URL
    private var watcher: FolderWatcher?
    private var known: [URL: Date] = [:]
    private let launched = Date()
    private var locationTimer: Timer?
    private var watchGeneration: UInt64 = 0
    private(set) var isPrimed = false
    private var scanInFlight = false
    private var scanPending = false
    /// Test hook called on the main actor whenever an initial listing result arrives.
    var onPrimeResult: (@MainActor (_ url: URL, _ accepted: Bool) -> Void)?

    private let mediaTypes: Set<String> = ["png", "jpg", "jpeg", "heic", "tiff", "tif", "gif", "pdf", "bmp", "mov", "mp4"]
    /// A movie that newly appears is a capture even when its creation date is old. Stills keep the 30-second rule.
    private static let movieExtensions: Set<String> = ["mov", "mp4"]

    /// How often to check whether the save folder moved (the ⌘⇧5 toolbar can change it behind our back).
    private static let locationCheckInterval: TimeInterval = 3
    /// Files made up to this long before launch still count as new, so a capture taken while we started isn't missed.
    private static let launchGrace: TimeInterval = 5
    /// Only files younger than this are treated as fresh captures.
    private static let freshAge: TimeInterval = 30
    /// How long to wait for macOS's screenshot tag before deciding a file isn't a capture.
    private static let tagGrace: TimeInterval = 5
    /// Gives the writer a beat to finish before we thumbnail the file.
    /// How long to wait before checking again on a file that's still being written, and how many times.
    private static let readyRetry: TimeInterval = 0.04
    private static let readyAttempts = 8

    init(
        store: ShotStore,
        folderProvider: @escaping @MainActor () -> URL = { ScreenshotPrefs.screenshotFolder },
        listDirectory: @escaping @Sendable (URL) -> [Item] = ScreenshotWatcher.listContents(of:)
    ) {
        self.store = store
        self.folderProvider = folderProvider
        self.listDirectory = listDirectory
        self.folder = folderProvider()
    }

    func start() {
        locationTimer?.invalidate()
        watch(folderProvider())
        locationTimer = Timer.scheduledTimer(withTimeInterval: Self.locationCheckInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkLocation() }
        }
    }

    func stop() {
        watchGeneration &+= 1
        locationTimer?.invalidate()
        locationTimer = nil
        watcher = nil
        isPrimed = false
        scanInFlight = false
        scanPending = false
    }

    func checkLocation() {
        let current = folderProvider()
        guard current.standardizedFileURL != folder.standardizedFileURL else { return }
        Log.library.notice("save-folder.changed from=\(self.folder.path, privacy: .public) to=\(current.path, privacy: .public)")
        watch(current)
    }

    private func watch(_ url: URL) {
        watchGeneration &+= 1
        let generation = watchGeneration
        let primeStarted = Date()
        folder = url
        known.removeAll()
        isPrimed = false
        scanInFlight = false
        scanPending = false
        watcher = FolderWatcher(url: url) { [weak self] in
            MainActor.assumeIsolated { self?.scheduleScan() }
        }
        let listDirectory = self.listDirectory
        listQueue.async { [weak self] in
            let items = listDirectory(url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishPriming(url: url, items: items, generation: generation, primeStarted: primeStarted)
                }
            }
        }
    }

    private func finishPriming(url: URL, items: [Item], generation: UInt64, primeStarted: Date) {
        guard generation == watchGeneration else {
            onPrimeResult?(url, false)
            return
        }
        known.removeAll(keepingCapacity: true)
        var arrivedDuringPrime: [Item] = []
        for item in items {
            let ext = item.url.pathExtension.lowercased()
            let arrivedAfterStart = item.created > primeStarted
                || (Self.movieExtensions.contains(ext) && item.modified > primeStarted)
            if arrivedAfterStart {
                arrivedDuringPrime.append(item)
            } else {
                known[item.url] = item.modified
            }
        }
        isPrimed = true
        onPrimeResult?(url, true)
        Log.library.notice("watch.start path=\(url.path, privacy: .public) existing=\(self.known.count)")
        if !arrivedDuringPrime.isEmpty {
            process(items: arrivedDuringPrime, now: Date())
        }
        if scanPending {
            scanPending = false
            scheduleScan()
        }
    }

    /// Files already in `url` stay unimported. A later scan adds only what appears after this.
    func rememberExisting(in url: URL) {
        watchGeneration &+= 1
        folder = url
        known.removeAll()
        for item in listDirectory(url) { known[item.url] = item.modified }
        isPrimed = true
        scanInFlight = false
        scanPending = false
    }

    nonisolated static func listContents(of folder: URL) -> [Item] {
        let keys: [URLResourceKey] = [.creationDateKey, .contentModificationDateKey, .isRegularFileKey]
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        } catch {
            Log.library.error("watch.list-failed path=\(folder.path, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            return []
        }
        return urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return nil }
            return Item(url: url, created: v.creationDate ?? .distantPast, modified: v.contentModificationDate ?? .distantPast)
        }
    }

    private func scheduleScan() {
        guard isPrimed else {
            scanPending = true
            return
        }
        guard !scanInFlight else {
            scanPending = true
            return
        }
        scanInFlight = true
        let generation = watchGeneration
        let url = folder
        let scanStarted = Date()
        let listDirectory = self.listDirectory
        listQueue.async { [weak self] in
            let items = listDirectory(url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.finishScan(items: items, generation: generation, now: scanStarted)
                }
            }
        }
    }

    private func finishScan(items: [Item], generation: UInt64, now: Date) {
        guard generation == watchGeneration else { return }
        scanInFlight = false
        process(items: items, now: now)
        if scanPending {
            scanPending = false
            scheduleScan()
        }
    }

    func scan(now: Date = Date()) {
        process(items: listDirectory(folder), now: now)
    }

    private func process(items: [Item], now: Date) {
        let startedWatching = launched.addingTimeInterval(-Self.launchGrace)
        for item in items {
            if let previous = known[item.url] {
                if item.modified > previous {
                    known[item.url] = item.modified
                    store.fileChanged(item.url)
                }
                continue
            }
            let ext = item.url.pathExtension.lowercased()
            guard mediaTypes.contains(ext) else {
                known[item.url] = item.modified
                Log.library.debug("watch.skipped file=\(item.url.lastPathComponent, privacy: .public) reason=not-media")
                continue
            }
            // macOS dates a recording from when it started and moves the finished file in one step,
            // so a long native movie is already older than 30 seconds when it first appears.
            if Self.movieExtensions.contains(ext) {
                known[item.url] = item.modified
                Log.library.notice("capture.new file=\(item.url.lastPathComponent, privacy: .public) kind=movie")
                addWhenReady(item.url, created: item.created)
                continue
            }
            let age = now.timeIntervalSince(item.created)
            let fresh = item.created > startedWatching && age < Self.freshAge
            guard fresh else {
                known[item.url] = item.modified
                Log.library.debug("watch.skipped file=\(item.url.lastPathComponent, privacy: .public) reason=not-fresh")
                continue
            }
            if CaptureFile.isCapture(item.url) {
                known[item.url] = item.modified
                Log.library.notice("capture.new file=\(item.url.lastPathComponent, privacy: .public)")
                addWhenReady(item.url, created: item.created)
            } else if age > Self.tagGrace {
                // Not a screenshot, stop looking at it.
                known[item.url] = item.modified
                Log.library.debug("watch.skipped file=\(item.url.lastPathComponent, privacy: .public) reason=not-capture")
            }
            // Otherwise leave it unknown: the screenshot metadata may land a moment later.
        }
        store.pruneMissing()
    }

    /// Adds a capture as soon as it reads back complete. macOS writes screenshots in one go, so that's
    /// usually straight away; a file still being written gets a few short retries.
    private func addWhenReady(_ url: URL, created: Date, attempt: Int = 0) {
        guard !CaptureFile.isComplete(url), attempt < Self.readyAttempts else {
            if attempt > 0 { Log.library.debug("capture.ready file=\(url.lastPathComponent, privacy: .public) retries=\(attempt)") }
            // Taken with the Mac's own shortcuts (⇧⌘3, ⇧⌘5…): Foveo's own captures arrive another way.
            if !CaptureFile.wasMadeHere(url) {
                ActivityLog.record(.nativeCapture, ["kind": LibraryIndex.kind(of: url)?.rawValue ?? "other"])
            }
            store.addCapture(url, created: created)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.readyRetry) { [weak self] in
            self?.addWhenReady(url, created: created, attempt: attempt + 1)
        }
    }
}
