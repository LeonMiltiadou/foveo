import AppKit
import ApplicationServices

/// A window of this session's, and how it came to be the agent's. `opened`: a new window the session's open (or
/// one of its steps) brought up; `launched`: its app was not running before the open; `borrowed`: the person's
/// own window the agent worked in, or one the person took back. Borrowed windows are never tucked away.
struct HandsAgentWindow: Equatable {
    enum Origin: String, Equatable { case opened, launched, borrowed }
    enum Parked: String, Equatable { case hidden, minimized }

    let id: CGWindowID
    let pid: pid_t
    var bundle: String
    var app: String = ""
    var title: String = ""
    var origin: Origin
    /// Monotonic seconds: the least recently used window is tucked away first.
    var lastUsed: TimeInterval
    var parked: Parked?
    /// Some apps stop enumerating a minimized window. Keep its exact AX object
    /// only until it is restored, adopted, closed or the session ends.
    var minimizedElement: AXUIElement?
    var display: CGDirectDisplayID?

    var tidy: Bool { origin != .borrowed }
}

/// A window as the window server lists it, on any Space.
struct HandsDesktopWindow: Equatable {
    let id: CGWindowID
    let pid: pid_t
    /// Top-left global points.
    let bounds: CGRect
    let onScreen: Bool
}

struct HandsDesktopDisplay: Equatable {
    let id: CGDirectDisplayID
    /// Top-left global points.
    let frame: CGRect
}

/// Studio → Hands → Tidy desktop, from `hands.json`.
struct HandsDesktopSettings: Equatable {
    var tidy = true
    /// Agent windows on screen per display; 0 is no limit.
    var maxVisible = 2
    /// "auto": hide a single-window app or minimize one window. "minimize": always minimize.
    var park = "auto"
    /// "leave", "hide", or "close_opened": what a session's end does with its windows.
    var onEnd = "leave"

    init(tidy: Bool = true, maxVisible: Int = 2, park: String = "auto", onEnd: String = "leave") {
        self.tidy = tidy
        self.maxVisible = maxVisible
        self.park = park
        self.onEnd = onEnd
    }

    init(policy: JSONObject) {
        let desktop = policy["desktop"] as? JSONObject ?? [:]
        self.init(tidy: desktop["tidy"] as? Bool ?? true, maxVisible: desktop["max_visible"] as? Int ?? 2,
                  park: desktop["park"] as? String ?? "auto", onEnd: desktop["on_end"] as? String ?? "leave")
    }
}

enum HandsCloseSkipReason: String, Equatable {
    case unsavedChanges = "unsaved_changes"
    case sheetOpen = "sheet_open"
    case closeUnavailable = "close_unavailable"
}

enum HandsCloseAttempt: Equatable {
    case closed
    case skipped(HandsCloseSkipReason)
}

struct HandsClosedWindowRecord: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let app: String
    let title: String
    let origin: HandsAgentWindow.Origin
    var terminatedApp: Bool = false

    var json: JSONObject {
        var out: JSONObject = ["id": "window:\(id)", "origin": origin.rawValue]
        if !app.isEmpty { out["app"] = String(app.prefix(200)) }
        if !title.isEmpty { out["title"] = String(title.prefix(300)) }
        if terminatedApp { out["terminated_app"] = true }
        return out
    }
}

struct HandsSkippedWindowRecord: Equatable {
    let id: CGWindowID
    let app: String
    let title: String
    let reason: HandsCloseSkipReason

    var json: JSONObject {
        var out: JSONObject = ["id": "window:\(id)", "reason": reason.rawValue]
        if !app.isEmpty { out["app"] = String(app.prefix(200)) }
        if !title.isEmpty { out["title"] = String(title.prefix(300)) }
        return out
    }
}

struct HandsCloseOpenedResult: Equatable {
    var closed: [HandsClosedWindowRecord] = []
    var skippedUnsaved: [HandsSkippedWindowRecord] = []
}

/// What tidying needs from macOS. The real one below; a fake in tests, so nothing on screen moves.
protocol HandsDesktopSystem: AnyObject {
    func windows() -> [HandsDesktopWindow]
    func displays() -> [HandsDesktopDisplay]
    /// A sheet or dialog is open on it: never tucked away mid-question.
    func busy(_ window: HandsAgentWindow) -> Bool
    func hide(pid: pid_t) -> Bool
    func unhide(pid: pid_t) -> Bool
    func minimize(_ window: inout HandsAgentWindow) -> Bool
    func restore(_ window: HandsAgentWindow) -> Bool
    /// Safely closes a clean opened/launched window via `AXCloseButton` `AXPress`; skips unsaved/sheet-open windows.
    func closeIfClean(_ window: HandsAgentWindow) -> HandsCloseAttempt
    /// Gracefully terminates a `.launched` app (`NSRunningApplication.terminate()`, never `forceTerminate`) when 0 windows remain.
    func terminateIfNoWindows(pid: pid_t) -> Bool
    /// Optional dirty-state probe for `opened_windows` inventory (`true` = unsaved, `false` = clean, `nil` = unreadable).
    func isDirty(_ window: HandsAgentWindow) -> Bool?
}

extension HandsDesktopSystem {
    func closeIfClean(_ window: HandsAgentWindow) -> HandsCloseAttempt { .skipped(.closeUnavailable) }
    func terminateIfNoWindows(pid: pid_t) -> Bool { false }
    func isDirty(_ window: HandsAgentWindow) -> Bool? { nil }
}

/// Tidy desktop: the windows this session opened, so at most N of them show on each display at once. The
/// least recently used ones are hidden or minimized. Only windows the
/// session opened are eligible. The registry lasts for one session.
final class HandsDesktop: @unchecked Sendable {
    private let lock = NSLock()
    private var registry = [CGWindowID: HandsAgentWindow]()
    /// Windows confirmed closed during this session are no longer offered.
    private var tombstones = Set<CGWindowID>()
    /// Managed (`.opened` / `.launched`) windows mutated by Hands text/content edits and not yet
    /// confirmed saved, so `close_opened` never closes an edited untitled document if `AXEdited` lags.
    private var dirtyByAgent = Set<CGWindowID>()
    let system: HandsDesktopSystem
    var allowed: () -> Bool = { true }
    var settings: () -> HandsDesktopSettings = { HandsDesktopSettings() }
    var onTuckedChange: () -> Void = {}
    /// desktop.parked events: window, how.
    var onParked: (CGWindowID, String) -> Void = { _, _ in }
    var clock: () -> TimeInterval = { HandsSessionMachine.uptime }

    init(system: HandsDesktopSystem) { self.system = system }

    // MARK: Registry

    /// A person taking over a window can change Show without another command.
    /// Notify outside the registry lock and let the bar read the latest count.
    private func updateRegistry<T>(_ change: () -> T) -> T {
        let (result, changed) = lock.withLock {
            let before = registry.values.filter { $0.parked != nil }.count
            let result = change()
            return (result, before != registry.values.filter { $0.parked != nil }.count)
        }
        if changed { onTuckedChange() }
        return result
    }

    /// A window the session uses. A borrowed window stays borrowed; a window seen again only gets fresher.
    func register(_ id: CGWindowID, pid: pid_t, bundle: String, origin: HandsAgentWindow.Origin, app: String = "", title: String = "") {
        let now = clock()
        updateRegistry {
            tombstones.remove(id)
            if var known = registry[id], known.pid == pid {
                // A second open observes an existing window. Only a human adoption transfers it.
                known.lastUsed = now
                if !app.isEmpty { known.app = app }
                if !title.isEmpty { known.title = title }
                registry[id] = known
            } else {
                dirtyByAgent.remove(id)
                registry[id] = HandsAgentWindow(id: id, pid: pid, bundle: bundle, app: app, title: title, origin: origin, lastUsed: now)
            }
        }
    }

    func used(_ id: CGWindowID, app: String = "", title: String = "") {
        let now = clock()
        lock.withLock {
            registry[id]?.lastUsed = now
            if !app.isEmpty { registry[id]?.app = app }
            if !title.isEmpty { registry[id]?.title = title }
        }
    }

    func window(_ id: CGWindowID) -> HandsAgentWindow? { lock.withLock { registry[id] } }
    var all: [HandsAgentWindow] { lock.withLock { Array(registry.values) } }
    /// Non-borrowed windows this session opened or launched, ordered by most recent use.
    var openedWindows: [HandsAgentWindow] {
        lock.withLock { registry.values.filter(\.tidy).sorted { $0.lastUsed > $1.lastUsed } }
    }
    /// Reconciles live windows before returning tucked windows so closed windows are pruned immediately
    /// whenever `targets()` / `allWindows()` or `showAll()` inspects the desktop.
    var parked: [HandsAgentWindow] {
        reconcile(system.windows())
        return lock.withLock { registry.values.filter { $0.parked != nil } }
    }
    var tuckedCount: Int { lock.withLock { registry.values.filter { $0.parked != nil }.count } }

    /// The person brought this app forward themselves: its windows are theirs now.
    func adopt(pid: pid_t) {
        updateRegistry {
            for (id, window) in registry where window.pid == pid && window.parked != .minimized {
                registry[id]?.origin = .borrowed
                registry[id]?.parked = nil
            }
        }
    }

    /// The person clicked in this window while a plan ran: it is theirs now.
    func adopt(window id: CGWindowID) {
        updateRegistry {
            registry[id]?.origin = .borrowed
            registry[id]?.parked = nil
            registry[id]?.minimizedElement = nil
        }
    }

    /// A stale window number must never transfer ownership to a different process.
    /// Pass `allowEmpty: true` only when the caller has positively verified zero windows exist.
    func reconcile(_ live: [HandsDesktopWindow], allowEmpty: Bool = false) {
        guard allowEmpty || !live.isEmpty else { return }
        let owners = Dictionary(live.map { ($0.id, $0.pid) }, uniquingKeysWith: { a, _ in a })
        updateRegistry {
            registry = registry.filter { owners[$0.key] == $0.value.pid }
            dirtyByAgent = dirtyByAgent.filter { registry[$0]?.tidy == true }
        }
    }

    /// The front on-screen window under a point, if it is the session's.
    func adopt(at point: CGPoint) {
        let hit = system.windows().first { $0.onScreen && $0.bounds.contains(point) && $0.pid != getpid() }
        if let hit { adopt(window: hit.id) }
    }

    func tombstone(_ id: CGWindowID) {
        updateRegistry {
            tombstones.insert(id)
            registry.removeValue(forKey: id)
            dirtyByAgent.remove(id)
        }
    }

    /// Marks a Hands-managed (`.opened` / `.launched`) window as holding unsaved agent edits.
    func markDirtyByAgent(_ id: CGWindowID) {
        lock.withLock {
            if let window = registry[id], window.tidy {
                dirtyByAgent.insert(id)
            }
        }
    }

    /// Clears agent-tracked dirty state ONLY when a save is confirmed or the window closes.
    func clearDirtyByAgent(_ id: CGWindowID) {
        lock.withLock {
            dirtyByAgent.remove(id)
        }
    }

    func isDirtyByAgent(_ id: CGWindowID) -> Bool {
        lock.withLock { dirtyByAgent.contains(id) }
    }

    func isTombstone(_ id: CGWindowID) -> Bool { lock.withLock { tombstones.contains(id) } }

    // MARK: Rules

    /// The display that holds more than half of the window, if any. A window parked in a corner by a tiling
    /// window manager (AeroSpace hides other workspaces that way) shows on none.
    static func display(of bounds: CGRect, in displays: [HandsDesktopDisplay]) -> CGDirectDisplayID? {
        let area = bounds.width * bounds.height
        guard area > 0 else { return nil }
        for display in displays {
            let overlap = bounds.intersection(display.frame)
            if !overlap.isNull, overlap.width * overlap.height > area / 2 { return display.id }
        }
        return nil
    }

    /// The agent windows to tuck away so no display shows more than `maxVisible` of them: the least recently used
    /// first, never one in `keep`, never a borrowed one, never one with a sheet or dialog open.
    static func toPark(_ windows: [HandsAgentWindow], live: [HandsDesktopWindow], displays: [HandsDesktopDisplay], maxVisible: Int,
                       keep: Set<CGWindowID>, busy: (HandsAgentWindow) -> Bool) -> [HandsAgentWindow] {
        guard maxVisible > 0 else { return [] }
        let byId = Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var perDisplay = [CGDirectDisplayID: [HandsAgentWindow]]()
        for window in windows where window.tidy && window.parked == nil {
            guard let now = byId[window.id], now.pid == window.pid, now.onScreen, let display = display(of: now.bounds, in: displays) else { continue }
            var placed = window
            placed.display = display
            perDisplay[display, default: []].append(placed)
        }
        var out = [HandsAgentWindow]()
        for (_, showing) in perDisplay.sorted(by: { $0.key < $1.key }) where showing.count > maxVisible {
            var extra = showing.count - maxVisible
            for window in showing.sorted(by: { $0.lastUsed < $1.lastUsed }) where extra > 0 {
                guard !keep.contains(window.id), !busy(window) else { continue }
                out.append(window)
                extra -= 1
            }
        }
        return out
    }

    /// App-wide hiding is safe only for a single managed window. Foveo itself is never hidden.
    static func how(_ window: HandsAgentWindow, mode: String, registry: [HandsAgentWindow], live: [HandsDesktopWindow]) -> HandsAgentWindow.Parked {
        guard mode == "auto", window.pid != getpid() else { return .minimized }
        // Hide affects the whole process, including windows on other desktops. With siblings,
        // minimize individually so restoring one cannot bring back more than the budget.
        guard registry.contains(where: { $0.id == window.id && $0.pid == window.pid && $0.tidy }),
              live.contains(where: { $0.id == window.id && $0.pid == window.pid && $0.onScreen }),
              !live.contains(where: { $0.pid == window.pid && $0.id != window.id }) else { return .minimized }
        return .hidden
    }

    // MARK: Tidying

    /// After an open, a rebind or an unpark: tucks away what is over the budget. Returns what it tucked.
    @discardableResult
    func enforce(keep: Set<CGWindowID>, reserving: CGWindowID? = nil) -> [(CGWindowID, HandsAgentWindow.Parked)] {
        let settings = settings()
        guard settings.tidy, settings.maxVisible > 0, allowed() else { return [] }
        var live = system.windows()
        reconcile(live)
        var windows = all
        // Account for the returning window before it enters the tiling layout.
        if let id = reserving, let index = windows.firstIndex(where: { $0.id == id }),
           let at = live.firstIndex(where: { $0.id == id && $0.pid == windows[index].pid }) {
            windows[index].parked = nil
            let row = live[at]
            live[at] = HandsDesktopWindow(id: id, pid: row.pid, bounds: row.bounds, onScreen: true)
        }
        let displays = system.displays()
        var out = [(CGWindowID, HandsAgentWindow.Parked)]()
        var tried = keep
        // A non-minimizable window must not exempt all later candidates. Try each
        // at most once and debit only moves that the desktop actually confirmed.
        while allowed() {
            let chosen = Self.toPark(windows, live: live, displays: displays, maxVisible: settings.maxVisible,
                                     keep: tried, busy: { [system] in system.busy($0) })
            guard !chosen.isEmpty else { break }
            for window in chosen {
                guard allowed() else { return out }
                tried.insert(window.id)
                if let how = park(window, mode: settings.park, allowed: allowed) {
                    out.append((window.id, how))
                    windows.removeAll { $0.id == window.id }
                } else if !system.windows().contains(where: { $0.id == window.id && $0.pid == window.pid && $0.onScreen }) {
                    // A late or ambiguous result may already have freed a slot.
                    // Never choose a second window based on the stale count.
                    windows.removeAll { $0.id == window.id }
                }
            }
        }
        return out
    }

    private func park(_ candidate: HandsAgentWindow, mode: String, allowed: () -> Bool) -> HandsAgentWindow.Parked? {
        func eligible() -> Bool {
            guard allowed(), !system.busy(candidate),
                  system.windows().contains(where: { $0.id == candidate.id && $0.pid == candidate.pid && $0.onScreen }),
                  let current = window(candidate.id), current.pid == candidate.pid, current.tidy, current.parked == nil,
                  current.lastUsed == candidate.lastUsed else { return false }
            return allowed()
        }
        guard eligible() else { return nil }
        let how: HandsAgentWindow.Parked
        var parked = candidate
        if Self.how(candidate, mode: mode, registry: all, live: system.windows()) == .hidden,
           allowed(), system.hide(pid: candidate.pid) {
            how = .hidden
        } else {
            guard eligible(), system.minimize(&parked) else { return nil }
            how = .minimized
        }
        let recorded = updateRegistry {
            guard registry[candidate.id]?.pid == candidate.pid, registry[candidate.id]?.tidy == true else { return false }
            registry[candidate.id]?.parked = how
            registry[candidate.id]?.minimizedElement = parked.minimizedElement
            return true
        }
        guard recorded else { return nil }
        onParked(candidate.id, how.rawValue)
        return how
    }

    /// A named target reserves its slot first. The person's Show action explicitly lifts the limit.
    @discardableResult
    func unpark(_ id: CGWindowID, reserve: Bool = false, activate: (HandsAgentWindow) -> Bool = { _ in true }) -> Bool {
        guard let window = window(id), window.tidy, let parked = window.parked else { return false }
        if reserve {
            enforce(keep: [id], reserving: id)
            let settings = settings()
            if settings.tidy, settings.maxVisible > 0 {
                // AX may have acknowledged minimization while the animation is
                // still running. Count actual visible siblings, even parked ones.
                let deadline = Date().addingTimeInterval(1.5)
                let displays = system.displays()
                while true {
                    guard allowed() else { return false }
                    let live = system.windows()
                    guard let target = live.first(where: { $0.id == id && $0.pid == window.pid }) else { return false }
                    guard let display = Self.display(of: target.bounds, in: displays) else { break }
                    let others = live.compactMap { row -> HandsAgentWindow? in
                        guard row.id != id, row.onScreen, Self.display(of: row.bounds, in: displays) == display,
                              let entry = self.window(row.id), entry.pid == row.pid, entry.tidy else { return nil }
                        return entry
                    }
                    if others.count < settings.maxVisible { break }
                    guard others.contains(where: { $0.parked != nil }), Date() < deadline else { return false }
                    Thread.sleep(forTimeInterval: 0.025)
                }
            }
        }
        func eligible() -> Bool {
            (!reserve || allowed()) && self.window(id) == window && system.windows().contains { $0.id == id && $0.pid == window.pid }
        }
        func visible() -> Bool { system.windows().contains { $0.id == id && $0.pid == window.pid && $0.onScreen } }
        guard eligible() else { return false }
        switch parked {
        case .hidden:
            guard system.unhide(pid: window.pid) else { return false }
        case .minimized:
            guard system.restore(window) else { return false }
        }
        // A verified restore can leave the window on its original Space.
        // Activate only after reservation and keep Show until it actually appears.
        guard eligible(), activate(window), parked != .minimized || visible() else { return false }
        shown(id)
        return true
    }

    func shown(_ id: CGWindowID) {
        let changed = updateRegistry {
            guard registry[id]?.parked != nil else { return false }
            registry[id]?.parked = nil
            registry[id]?.minimizedElement = nil
            return true
        }
        if changed { used(id); onParked(id, "shown") }
    }

    /// The bar's Show: every tucked-away window comes back.
    @discardableResult
    func showAll() -> Int {
        let tucked = parked
        return tucked.filter { unpark($0.id) }.count
    }

    /// Allowlisted non-document utility apps that never hold unsaved document state and do not
    /// expose `AXEdited`, so `close_opened` can still close them once titlebar reads succeed.
    static let nonDocumentBundles: Set<String> = [
        "com.apple.calculator",
        "com.apple.finder",
        "com.apple.Chess",
        "com.apple.Dictionary",
        "com.apple.ActivityMonitor",
        "com.apple.stocks",
        "com.apple.weather",
        "com.apple.clock",
        "com.apple.Maps",
    ]

    /// Hard safety gate for `tidy: "close_opened"`: fails closed whenever clean save state cannot
    /// be established. Refuses windows with open sheets, unsaved edits (`AXEdited` or `"Edited"`
    /// badge), an unreadable/missing close button, or unreadable/absent `AXEdited` on document apps.
    static func closeSafetyDecision(
        edited: Bool?,
        editedBadge: Bool?,
        sheetCount: Int,
        hasCloseButton: Bool,
        hasDocument: Bool = false,
        bundle: String = ""
    ) -> HandsCloseSkipReason? {
        if sheetCount > 0 { return .sheetOpen }
        if edited == true || editedBadge == true { return .unsavedChanges }
        if !hasCloseButton { return .closeUnavailable }
        if edited == false { return nil }
        if !hasDocument, editedBadge == false, nonDocumentBundles.contains(bundle) { return nil }
        return .closeUnavailable
    }

    /// Safely closes ONLY `.opened` and `.launched` windows (never `.borrowed`).
    /// Unsaved documents, windows with sheets, and windows without a readable close button are
    /// preserved and reported in `skippedUnsaved`. For `.launched` apps where ALL opened windows
    /// closed cleanly and 0 windows remain, calls graceful `terminate()` (never `forceTerminate`).
    func closeOpened() -> HandsCloseOpenedResult {
        reconcile(system.windows())
        let candidates = openedWindows
        var report = HandsCloseOpenedResult()
        var launchedPIDs = Set<pid_t>()
        var skippedPIDs = Set<pid_t>()
        var closedLaunchedPIDs = Set<pid_t>()

        for candidate in candidates where candidate.origin == .opened || candidate.origin == .launched {
            // Recheck current registry ownership right before closing so a window adopted to
            // `.borrowed` by the user while an earlier close was waiting is never closed.
            let (currentWindow, agentDirty) = lock.withLock {
                (registry[candidate.id], dirtyByAgent.contains(candidate.id))
            }
            guard let window = currentWindow,
                  window.origin == .opened || window.origin == .launched else { continue }
            if window.origin == .launched { launchedPIDs.insert(window.pid) }
            if agentDirty {
                skippedPIDs.insert(window.pid)
                report.skippedUnsaved.append(HandsSkippedWindowRecord(
                    id: window.id, app: window.app, title: window.title, reason: .unsavedChanges
                ))
                continue
            }
            switch system.closeIfClean(window) {
            case .closed:
                tombstone(window.id)
                if window.origin == .launched { closedLaunchedPIDs.insert(window.pid) }
                report.closed.append(HandsClosedWindowRecord(
                    id: window.id, pid: window.pid, app: window.app, title: window.title, origin: window.origin
                ))
            case .skipped(let reason):
                skippedPIDs.insert(window.pid)
                report.skippedUnsaved.append(HandsSkippedWindowRecord(
                    id: window.id, app: window.app, title: window.title, reason: reason
                ))
            }
        }

        for pid in launchedPIDs where closedLaunchedPIDs.contains(pid) && !skippedPIDs.contains(pid) {
            let remaining = system.windows().filter { $0.pid == pid }
            guard remaining.isEmpty else { continue }
            if system.terminateIfNoWindows(pid: pid) {
                for index in report.closed.indices where report.closed[index].pid == pid {
                    report.closed[index].terminatedApp = true
                }
            }
        }
        return report
    }

    /// The session ended: "hide" tucks away opened windows, "close_opened" safely closes clean
    /// opened/launched windows (never touching borrowed or unsaved windows), and "leave" leaves them.
    /// Returns both hidden count and optional `closeOpened` report.
    func endWithReport(tidy: String?) -> (hidden: Int, closeReport: HandsCloseOpenedResult?) {
        let settings = settings()
        let mode = tidy ?? settings.onEnd
        var hidden = 0
        var closeReport: HandsCloseOpenedResult?
        if mode == "hide" {
            let live = system.windows()
            let showing = Set(live.filter(\.onScreen).map(\.id))
            for window in all where window.tidy && window.parked == nil && showing.contains(window.id) {
                if park(window, mode: settings.park, allowed: { true }) != nil { hidden += 1 }
            }
        } else if mode == "close_opened" {
            closeReport = closeOpened()
        }
        updateRegistry {
            registry.removeAll()
            tombstones.removeAll()
            dirtyByAgent.removeAll()
        }
        return (hidden, closeReport)
    }

    /// The session ended: "hide" tucks away every window it opened (overriding the setting when the agent
    /// asked), "leave" leaves them as they are. The registry ends with the session. Returns how many it hid.
    @discardableResult
    func end(tidy: String?) -> Int {
        endWithReport(tidy: tidy).hidden
    }
}

/// Nothing here closes a window.
/// The real desktop: the window server's list, Accessibility for minimizing, and NSRunningApplication for hiding.
final class HandsDesktopMac: HandsDesktopSystem {
    func windows() -> [HandsDesktopWindow] {
        HandsWindows.rows(CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)).compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0, let id = row[kCGWindowNumber as String] as? Int,
                  let pid = row[kCGWindowOwnerPID as String] as? Int else { return nil }
            let onScreen = row[kCGWindowIsOnscreen as String] as? Bool ?? false
            if !onScreen, let mem = row[kCGWindowMemoryUsage as String] as? Int, mem <= 0 { return nil }
            let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            return HandsDesktopWindow(id: CGWindowID(id), pid: pid_t(pid), bounds: bounds, onScreen: onScreen)
        }
    }

    func displays() -> [HandsDesktopDisplay] {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let frame = screen.frame
            return HandsDesktopDisplay(id: number.uint32Value, frame: CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height))
        }
    }

    func busy(_ window: HandsAgentWindow) -> Bool {
        HandsMacExecutor.onOwner(window.pid) {
            guard let windows = HandsWindows.respondingWindows(window.pid),
                  let element = windows.first(where: { HandsAX.windowID($0) == window.id }) else { return true }
            // An attached sheet or dialog protects this window. A minimized
            // sibling cannot be the app's active modal window.
            guard HandsWindows.sheetElements(of: element).isEmpty,
                  !["AXDialog", "AXSystemDialog"].contains(HandsAX.string(element, kAXSubroleAttribute) ?? "") else { return true }
            return windows.contains { sibling in
                guard HandsAX.attribute(sibling, kAXMinimizedAttribute) as? Bool != true else { return false }
                if HandsAX.attribute(sibling, kAXModalAttribute) as? Bool == true { return true }
                guard ["AXDialog", "AXSystemDialog"].contains(HandsAX.string(sibling, kAXSubroleAttribute) ?? "") else { return false }
                guard let id = HandsAX.windowID(sibling) else { return true }
                return self.windows().contains { $0.id == id && $0.pid == window.pid && $0.onScreen }
            }
        }
    }

    func hide(pid: pid_t) -> Bool {
        guard pid != getpid(), let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.hide() && waitForChange { app.isHidden }
    }

    func unhide(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return !app.isHidden || (app.unhide() && waitForChange { !app.isHidden })
    }

    private func waitForChange(_ check: () -> Bool, timeout: TimeInterval = 1.5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if check() { return true }
            Thread.sleep(forTimeInterval: 0.025)
        } while Date() < deadline
        return false
    }

    func isDirty(_ window: HandsAgentWindow) -> Bool? {
        guard window.pid != getpid() else { return nil }
        return HandsMacExecutor.onOwner(window.pid) {
            guard let element = HandsWindows.element(for: window.id, pid: window.pid) ?? window.minimizedElement,
                  HandsAX.windowID(element) == window.id else { return nil }
            let state = HandsObserved.DocumentSaveState.read(window: element)
            if state.edited == true || state.editedBadge == true { return true }
            if state.edited == false && state.editedBadge == false { return false }
            return nil
        }
    }

    func closeIfClean(_ window: HandsAgentWindow) -> HandsCloseAttempt {
        guard window.pid != getpid(), window.tidy else { return .skipped(.closeUnavailable) }
        enum ClosePrep {
            case press(AXUIElement, window: AXUIElement)
            case skip(HandsCloseSkipReason)
        }
        let prep: ClosePrep = HandsMacExecutor.onOwner(window.pid) {
            let candidate = HandsWindows.element(for: window.id, pid: window.pid) ?? window.minimizedElement
            guard let element = candidate, HandsAX.windowID(element) == window.id else {
                return .skip(.closeUnavailable)
            }
            let sheets = HandsWindows.sheetElements(of: element)
            let saveState = HandsObserved.DocumentSaveState.read(window: element)
            let hasDocument = !(HandsAX.string(element, "AXDocument") ?? "").isEmpty
            let closeButton = HandsAX.related(element, kAXCloseButtonAttribute)
            let canPressClose: Bool = {
                guard let closeButton else { return false }
                var names: CFArray?
                guard AXUIElementCopyActionNames(closeButton, &names) == .success,
                      let list = names as? [String], list.contains(kAXPressAction as String) else { return false }
                return HandsAX.attribute(closeButton, kAXEnabledAttribute) as? Bool != false
            }()
            if let skip = HandsDesktop.closeSafetyDecision(
                edited: saveState.edited,
                editedBadge: saveState.editedBadge,
                sheetCount: sheets.count,
                hasCloseButton: canPressClose,
                hasDocument: hasDocument,
                bundle: window.bundle
            ) {
                return .skip(skip)
            }
            return .press(closeButton!, window: element)
        }
        guard case .press(let closeButton, let element) = prep else {
            if case .skip(let reason) = prep { return .skipped(reason) }
            return .skipped(.closeUnavailable)
        }
        let pressed = HandsMacExecutor.onOwner(window.pid) {
            HandsAX.performActionResult(closeButton, kAXPressAction as CFString, timeout: 1.5).mayHaveActed
        }
        guard pressed else { return .skipped(.closeUnavailable) }
        let closed = waitForChange({
            !self.windows().contains { $0.id == window.id && $0.pid == window.pid }
                || HandsMacExecutor.onOwner(window.pid, { HandsAX.isGone(element) })
        }, timeout: 0.5)
        if closed { return .closed }
        let sheetPopped = HandsMacExecutor.onOwner(window.pid) {
            !HandsWindows.sheetElements(of: element).isEmpty
        }
        return .skipped(sheetPopped ? .sheetOpen : .closeUnavailable)
    }

    func terminateIfNoWindows(pid: pid_t) -> Bool {
        guard pid != getpid(),
              let app = NSRunningApplication(processIdentifier: pid),
              !app.isTerminated else { return false }
        guard windows().filter({ $0.pid == pid }).isEmpty else { return false }
        guard app.terminate() else { return false }
        return waitForChange({ app.isTerminated }, timeout: 1.0)
    }

    func minimize(_ window: inout HandsAgentWindow) -> Bool {
        let id = window.id, pid = window.pid
        guard let element = HandsMacExecutor.onOwner(pid, { HandsWindows.element(for: id, pid: pid) }) else { return false }
        let accepted = HandsMacExecutor.onOwner(pid) {
            HandsAX.windowID(element) == id &&
                AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
        }
        guard accepted else { return false }
        // Check the receipt immediately. By the time the window is off screen
        // the app may no longer expose its minimized state through AX.
        guard waitForChange({
            if let minimized = HandsMacExecutor.onOwner(pid, { HandsAX.attribute(element, kAXMinimizedAttribute) as? Bool }) {
                return minimized
            }
            return windows().contains { $0.id == id && $0.pid == pid && !$0.onScreen }
        }) else { return false }
        window.minimizedElement = element
        return true
    }

    func restore(_ window: HandsAgentWindow) -> Bool {
        let pid = window.pid, id = window.id
        guard let original = window.minimizedElement else { return false }
        let accepted = HandsMacExecutor.onOwner(pid) {
            // Never substitute a sibling or a new window reusing the same number.
            if let current = HandsWindows.element(for: id, pid: pid), !CFEqual(original, current) { return false }
            if let number = HandsAX.windowID(original), number != id { return false }
            guard HandsAX.attribute(original, kAXMinimizedAttribute) as? Bool != false else { return true }
            return AXUIElementSetAttributeValue(original, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success
        }
        guard accepted else { return false }
        if waitForChange({ self.windows().contains { $0.id == id && $0.pid == pid && $0.onScreen } }) { return true }
        // The window still belongs to this app but may be on a different Space.
        return HandsMacExecutor.onOwner(pid) {
            HandsAX.windowID(original) == id && HandsAX.attribute(original, kAXMinimizedAttribute) as? Bool == false
        }
    }
}
