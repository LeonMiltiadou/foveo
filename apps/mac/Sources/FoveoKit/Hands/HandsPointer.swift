import AppKit
import Carbon

/// Pointer gestures for canvases, sliders and drawing (click_at, drag, stroke). Points arrive in the step's
/// space and are mapped into the bound window; a point outside it is refused, never clamped onto something
/// else. Every gesture checks the gate before each move and always releases a button it pressed.
enum HandsPointer {
    /// [x, y] or {x, y}, as the schema allows.
    static func coordinates(_ value: Any?) -> (Double, Double)? {
        if let pair = value as? [Any], pair.count == 2, let x = HandsValidator.number(pair[0]), let y = HandsValidator.number(pair[1]) {
            return (x, y)
        }
        if let object = value as? JSONObject, let x = HandsValidator.number(object["x"]), let y = HandsValidator.number(object["y"]) {
            return (x, y)
        }
        return nil
    }

    /// A point in the step's space as global display points (top-left origin, the space CGEvent uses), or nil
    /// when it falls outside the window. normalized: 0 to 1 across the window. window: points from its top-left.
    static func map(_ x: Double, _ y: Double, space: String, in frame: CGRect) -> CGPoint? {
        guard frame.width >= 2, frame.height >= 2, x.isFinite, y.isFinite, x >= 0, y >= 0 else { return nil }
        let local: CGPoint
        if space == "window" {
            guard x <= Double(frame.width), y <= Double(frame.height) else { return nil }
            local = CGPoint(x: x, y: y)
        } else {
            guard x <= 1, y <= 1 else { return nil }
            local = CGPoint(x: x * Double(frame.width), y: y * Double(frame.height))
        }
        // The far edge belongs to whatever is next to the window: stay one point inside it.
        return CGPoint(x: min(frame.minX + local.x, frame.maxX - 1), y: min(frame.minY + local.y, frame.maxY - 1))
    }

    /// `count` positions along the line through `points`: every point given is kept (so a corner is drawn as
    /// a corner), and the rest are shared out between the segments by length, evenly spaced within each.
    static func path(through points: [CGPoint], count: Int) -> [CGPoint] {
        guard let first = points.first else { return [] }
        guard points.count > 1 else { return [first] }
        let segments = zip(points, points.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        let total = segments.reduce(0, +)
        let count = max(count, points.count, 2)
        guard total > 0 else { return Array(repeating: first, count: count) }
        let between = count - points.count
        var out = [CGPoint]()
        out.reserveCapacity(count)
        var walked: CGFloat = 0, shared = 0
        for (index, length) in segments.enumerated() {
            walked += length
            let upTo = Int((CGFloat(between) * walked / total).rounded())
            let extra = max(0, upTo - shared)
            shared += extra
            let a = points[index], b = points[index + 1]
            out.append(a)
            if extra > 0 {
                for step in 1...extra {
                    let t = CGFloat(step) / CGFloat(extra + 1)
                    out.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                }
            }
        }
        out.append(points[points.count - 1])
        return out
    }

    /// Moves of about 12 ms each across the duration, never fewer than the points given.
    static func samples(duration ms: Int, points: Int) -> Int { max(points, min(400, max(2, ms / 12))) }

    enum Result: Equatable {
        /// Stopped before the button went down: nothing reached the app.
        case notStarted
        /// The person took over (or a stop landed) after the button went down. It was released at once.
        case interrupted
        /// The next point no longer showed in the window (something came over it). Nothing more was sent, and
        /// a pressed button was released.
        case blocked
        case completed
    }

    /// One left-button gesture: move to the start, press, drag through the rest, release.
    /// `running` and `clear` (the point still shows in the window) are checked before every event. The release
    /// exists before the press is sent, and whatever happens after the press it is posted at the last point the
    /// pointer reached, so macOS is never left holding a button.
    static func press(along path: [CGPoint], interval: TimeInterval, running: () -> Bool, clear: (CGPoint) -> Bool = { _ in true },
                      event: (CGEventType, CGPoint) -> CGEvent?, post: (CGEvent) -> Void, pause: (TimeInterval) -> Void) -> Result {
        guard let first = path.first, running() else { return .notStarted }
        guard clear(first) else { return .blocked }
        guard let move = event(.mouseMoved, first) else { return .notStarted }
        post(move)
        pause(interval)
        guard running() else { return .notStarted }
        guard clear(first) else { return .blocked }
        guard let down = event(.leftMouseDown, first), let up = event(.leftMouseUp, first) else { return .notStarted }
        var last = first
        post(down)
        defer {
            up.location = last
            post(up)
        }
        for point in path.dropFirst() {
            pause(interval)
            guard running() else { return .interrupted }
            guard clear(point) else { return .blocked }
            guard let drag = event(.leftMouseDragged, point) else { return .interrupted }
            post(drag)
            last = point
        }
        pause(interval)
        guard running() else { return .interrupted }
        // The release still goes out (deferred) if something came over the last point; it is reported.
        return clear(last) ? .completed : .blocked
    }

    /// One click (or a double click) at a point, left or right. A press already sent always gets its release.
    static func click(at point: CGPoint, clicks: Int, right: Bool, interval: TimeInterval, running: () -> Bool,
                      clear: (CGPoint) -> Bool = { _ in true },
                      event: (CGEventType, CGPoint, _ clickState: Int) -> CGEvent?, post: (CGEvent) -> Void,
                      pause: (TimeInterval) -> Void) -> Result {
        guard running() else { return .notStarted }
        guard clear(point) else { return .blocked }
        guard let move = event(.mouseMoved, point, 0) else { return .notStarted }
        post(move)
        pause(interval)
        let (downType, upType): (CGEventType, CGEventType) = right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        for click in 1...max(1, min(2, clicks)) {
            guard running() else { return click == 1 ? .notStarted : .interrupted }
            guard clear(point) else { return .blocked }
            // The release exists before the press is sent.
            guard let down = event(downType, point, click), let up = event(upType, point, click) else { return click == 1 ? .notStarted : .interrupted }
            post(down)
            var covered = false
            do {
                defer { post(up) }
                pause(0.03)
                covered = !clear(point)
            }
            if covered { return .blocked }
            if click < clicks { pause(0.06) }
        }
        return .completed
    }
}

/// Finds a Mac app to open by bundle id or by name: running apps first, then the usual Applications folders.
enum HandsApps {
    static var folders: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities"]
            .map { URL(fileURLWithPath: $0) } + [home.appendingPathComponent("Applications")]
    }

    struct Found: Equatable {
        let url: URL
        let bundle: String
        let name: String
    }

    /// The app a step names, or nil. A name never reaches a path outside the folders searched.
    static func find(_ query: String, folders: [URL] = folders, running: [NSRunningApplication] = NSWorkspace.shared.runningApplications,
                     byBundle: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }) -> Found? {
        let wanted = query.trimmingCharacters(in: .whitespaces)
        guard !wanted.isEmpty, !wanted.contains("/"), !wanted.contains(":") else { return nil }
        let name = wanted.hasSuffix(".app") ? String(wanted.dropLast(4)) : wanted
        if let app = running.first(where: { $0.bundleIdentifier?.caseInsensitiveCompare(wanted) == .orderedSame })
            ?? running.first(where: { $0.activationPolicy == .regular && $0.localizedName?.caseInsensitiveCompare(name) == .orderedSame }),
           let url = app.bundleURL, let bundle = app.bundleIdentifier {
            return Found(url: url, bundle: bundle, name: app.localizedName ?? name)
        }
        if wanted.contains("."), !wanted.hasSuffix(".app"), let url = byBundle(wanted), let found = found(url) { return found }
        for folder in folders {
            let url = folder.appendingPathComponent(name + ".app")
            if FileManager.default.fileExists(atPath: url.path), let found = found(url) { return found }
            // Case differs ("freeform"): one directory read per folder, never a deep search.
            if let match = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?
                .first(where: { $0.caseInsensitiveCompare(name + ".app") == .orderedSame }),
               let found = found(folder.appendingPathComponent(match)) { return found }
        }
        return nil
    }

    static func found(_ url: URL) -> Found? {
        guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier else { return nil }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String) ?? url.deletingPathExtension().lastPathComponent
        return Found(url: url, bundle: id, name: name)
    }
}

/// How the Mac executor finds and opens apps and URLs: the real workspace, or a stand-in in tests.
/// Each open answers the processes whose windows count as what opened.
struct HandsOpener: Sendable {
    var find: @Sendable (String) -> HandsApps.Found?
    /// The app that would open a URL (the default browser), so its policy is checked before anything opens.
    var handler: @Sendable (URL) -> HandsApps.Found? = { _ in nil }
    var app: @Sendable (HandsApps.Found) -> Result<Set<pid_t>, HandsMacExecutor.Failure>
    var url: @Sendable (URL) -> Result<Set<pid_t>, HandsMacExecutor.Failure>
    /// Asks a running app that shows no window for one, as a click on its Dock icon does. Finder answers by
    /// opening a window on the home folder.
    var reopen: @Sendable (HandsApps.Found) -> Result<Set<pid_t>, HandsMacExecutor.Failure> = { _ in .failure(.init(code: "live_input_off")) }
    /// Whether the app is already running before it is opened (then a missing window is asked for by reopen).
    var running: @Sendable (HandsApps.Found) -> Bool = { !NSRunningApplication.runningApplications(withBundleIdentifier: $0.bundle).isEmpty }

    /// Sends a public Dock-equivalent `kAEReopenApplication` (`rapp`) Apple Event to a running process
    /// so windowless apps (e.g. Chrome or Preview with 0 windows) open a fresh document window.
    @discardableResult
    static func sendReopenEvent(pid: pid_t) -> Bool {
        var targetPID = pid
        let target = NSAppleEventDescriptor(descriptorType: DescType(typeKernelProcessID),
                                            bytes: &targetPID,
                                            length: MemoryLayout<pid_t>.size)
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                           eventID: AEEventID(kAEReopenApplication),
                                           targetDescriptor: target,
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        guard let desc = event.aeDesc else { return false }
        return AESendMessage(desc, nil, AESendMode(kAENoReply), Int(kAEDefaultTimeout)) == noErr
    }

    /// NSWorkspace. Without live input (tests, Foveo Dev) it opens nothing at all.
    static func workspace(live: Bool) -> HandsOpener {
        HandsOpener(
            find: { HandsApps.find($0) },
            handler: { NSWorkspace.shared.urlForApplication(toOpen: $0).flatMap(HandsApps.found) },
            app: { app in
                guard live else { return .failure(.init(code: "live_input_off")) }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                let done = DispatchSemaphore(value: 0)
                let launched = HandsAtomic(0)
                NSWorkspace.shared.openApplication(at: app.url, configuration: configuration) { running, _ in
                    launched.value = Int64(running?.processIdentifier ?? 0)
                    done.signal()
                }
                // Only an open macOS reports as done counts; an instance that happens to be running does not.
                guard done.wait(timeout: .now() + 10) == .success, launched.value > 0 else { return .failure(.init(code: "step_failed")) }
                var pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle).map(\.processIdentifier))
                pids.insert(pid_t(launched.value))
                return .success(pids)
            },
            url: { url in
                guard live else { return .failure(.init(code: "live_input_off")) }
                guard let browser = NSWorkspace.shared.urlForApplication(toOpen: url).flatMap({ Bundle(url: $0)?.bundleIdentifier }),
                      NSWorkspace.shared.open(url) else { return .failure(.init(code: "step_failed")) }
                // The browser may still be starting: give it a moment to have a process.
                for _ in 0..<50 {
                    let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: browser).map(\.processIdentifier))
                    if !pids.isEmpty { return .success(pids) }
                    Thread.sleep(forTimeInterval: 0.1)
                }
                return .failure(.init(code: "step_failed"))
            },
            reopen: { app in
                guard live else { return .failure(.init(code: "live_input_off")) }
                if app.bundle == "com.apple.finder" {
                    // Finder opens a folder in a new window: the home folder, as a new Finder window does.
                    guard NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser) else { return .failure(.init(code: "step_failed")) }
                } else {
                    // Send a Dock-equivalent reopen (`rapp`) Apple Event after activating so windowless apps
                    // (like Chrome or Preview with 0 open windows) create a new window instead of staying bare.
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = true
                    NSWorkspace.shared.openApplication(at: app.url, configuration: configuration, completionHandler: nil)
                    let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle)
                    for instance in running {
                        _ = HandsOpener.sendReopenEvent(pid: instance.processIdentifier)
                    }
                }
                return .success(Set(NSRunningApplication.runningApplications(withBundleIdentifier: app.bundle).map(\.processIdentifier)))
            })
    }
}
