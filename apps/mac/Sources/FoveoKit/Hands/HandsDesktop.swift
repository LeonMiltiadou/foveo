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
    var origin: Origin
    /// Monotonic seconds: the least recently used window is tucked away first.
    var lastUsed: TimeInterval
    var parked: Parked?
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
    /// "auto": hide the app when every window of it showing is the agent's, else minimize. "minimize": always.
    var park = "auto"
    /// "leave" or "hide": what a session's end does with its windows.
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

/// What tidying needs from macOS. The real one below; a fake in tests, so nothing on screen moves.
protocol HandsDesktopSystem: AnyObject {
    func windows() -> [HandsDesktopWindow]
    func displays() -> [HandsDesktopDisplay]
    /// A sheet or dialog is open on it: never tucked away mid-question.
    func busy(_ window: HandsAgentWindow) -> Bool
    func hide(pid: pid_t) -> Bool
    func unhide(pid: pid_t)
    func minimize(_ window: HandsAgentWindow, _ on: Bool) -> Bool
}

/// Tidy desktop: the windows this session opened, so at most N of them show on each display at once. The
/// least recently used ones are tucked away (the app hidden, or the window minimized), never closed, never
/// moved to another Space, and never one the person had open. In memory only: a session's registry ends with it.
final class HandsDesktop: @unchecked Sendable {
    private let lock = NSLock()
    private var registry = [CGWindowID: HandsAgentWindow]()
    /// Windows Foveo saw close, or that Accessibility lost while their app was in front: never offered again.
    private var tombstones = Set<CGWindowID>()
    let system: HandsDesktopSystem
    var settings: () -> HandsDesktopSettings = { HandsDesktopSettings() }
    /// desktop.parked events: window, how.
    var onParked: (CGWindowID, String) -> Void = { _, _ in }
    var clock: () -> TimeInterval = { HandsSessionMachine.uptime }

    init(system: HandsDesktopSystem) { self.system = system }

    // MARK: Registry

    /// A window the session uses. A borrowed window stays borrowed; a window seen again only gets fresher.
    func register(_ id: CGWindowID, pid: pid_t, bundle: String, origin: HandsAgentWindow.Origin) {
        let now = clock()
        lock.withLock {
            tombstones.remove(id)
            if var known = registry[id] {
                known.lastUsed = now
                if origin == .borrowed { known.origin = .borrowed }
                registry[id] = known
            } else {
                registry[id] = HandsAgentWindow(id: id, pid: pid, bundle: bundle, origin: origin, lastUsed: now)
            }
        }
    }

    func used(_ id: CGWindowID) {
        let now = clock()
        lock.withLock { registry[id]?.lastUsed = now }
    }

    func window(_ id: CGWindowID) -> HandsAgentWindow? { lock.withLock { registry[id] } }
    var all: [HandsAgentWindow] { lock.withLock { Array(registry.values) } }
    var parked: [HandsAgentWindow] { lock.withLock { registry.values.filter { $0.parked != nil } } }
    var tuckedCount: Int { parked.count }

    /// The person brought this app forward themselves: its windows are theirs now.
    func adopt(pid: pid_t) {
        lock.withLock {
            for (id, window) in registry where window.pid == pid && window.parked == nil { registry[id]?.origin = .borrowed }
        }
    }

    /// The person clicked in this window while a plan ran: it is theirs now.
    func adopt(window id: CGWindowID) { lock.withLock { registry[id]?.origin = .borrowed } }

    /// The front on-screen window under a point, if it is the session's.
    func adopt(at point: CGPoint) {
        let hit = system.windows().first { $0.onScreen && $0.bounds.contains(point) && $0.pid != getpid() }
        if let hit { adopt(window: hit.id) }
    }

    func tombstone(_ id: CGWindowID) {
        lock.withLock {
            tombstones.insert(id)
            registry.removeValue(forKey: id)
        }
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
            guard let now = byId[window.id], now.onScreen, let display = display(of: now.bounds, in: displays) else { continue }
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

    /// Hide the app when every window of it on screen is the session's (and the setting allows it); otherwise
    /// minimize just this window. Foveo itself is never hidden.
    static func how(_ window: HandsAgentWindow, mode: String, registry: [HandsAgentWindow], live: [HandsDesktopWindow]) -> HandsAgentWindow.Parked {
        guard mode == "auto", window.pid != getpid() else { return .minimized }
        let ours = Set(registry.filter { $0.pid == window.pid && $0.tidy }.map(\.id))
        let showing = live.filter { $0.pid == window.pid && $0.onScreen }
        return showing.allSatisfy { ours.contains($0.id) } ? .hidden : .minimized
    }

    // MARK: Tidying

    /// After an open, a rebind or an unpark: tucks away what is over the budget. Returns what it tucked.
    @discardableResult
    func enforce(keep: Set<CGWindowID>) -> [(CGWindowID, HandsAgentWindow.Parked)] {
        let settings = settings()
        guard settings.tidy else { return [] }
        let live = system.windows()
        let windows = all
        let chosen = Self.toPark(windows, live: live, displays: system.displays(), maxVisible: settings.maxVisible, keep: keep,
                                 busy: { [system] in system.busy($0) })
        var out = [(CGWindowID, HandsAgentWindow.Parked)]()
        var hiddenApps = Set<pid_t>()
        for window in chosen {
            if hiddenApps.contains(window.pid) { continue }
            if let how = park(window, mode: settings.park, live: live, keep: keep) {
                out.append((window.id, how))
                if how == .hidden { hiddenApps.insert(window.pid) }
            }
        }
        return out
    }

    private func park(_ window: HandsAgentWindow, mode: String, live: [HandsDesktopWindow], keep: Set<CGWindowID>) -> HandsAgentWindow.Parked? {
        var how = Self.how(window, mode: mode, registry: all, live: live)
        // Hiding the app would take a window the plan keeps with it.
        if how == .hidden, all.contains(where: { $0.pid == window.pid && keep.contains($0.id) }) { how = .minimized }
        switch how {
        case .hidden:
            guard system.hide(pid: window.pid) else { return nil }
            let showing = Set(live.filter { $0.pid == window.pid && $0.onScreen }.map(\.id))
            lock.withLock { for id in showing { registry[id]?.parked = .hidden } }
            for id in showing { onParked(id, "hidden") }
        case .minimized:
            guard system.minimize(window, true) else { return nil }
            lock.withLock { registry[window.id]?.parked = .minimized }
            onParked(window.id, "minimized")
        }
        return how
    }

    /// Brings a tucked-away window back (before a plan uses it). True when it was tucked away.
    @discardableResult
    func unpark(_ id: CGWindowID) -> Bool {
        guard let window = window(id), let parked = window.parked else { return false }
        switch parked {
        case .hidden:
            system.unhide(pid: window.pid)
            let back = lock.withLock { () -> [CGWindowID] in
                let ids = registry.values.filter { $0.pid == window.pid && $0.parked == .hidden }.map(\.id)
                for id in ids { registry[id]?.parked = nil }
                return ids
            }
            for id in back { onParked(id, "shown") }
        case .minimized:
            _ = system.minimize(window, false)
            lock.withLock { registry[id]?.parked = nil }
            onParked(id, "shown")
        }
        used(id)
        return true
    }

    /// The bar's Show: every tucked-away window comes back.
    @discardableResult
    func showAll() -> Int {
        let tucked = parked
        for window in tucked { unpark(window.id) }
        return tucked.count
    }

    /// The session ended: "hide" tucks away every window it opened (overriding the setting when the agent
    /// asked), "leave" leaves them as they are. The registry ends with the session. Returns how many it hid.
    @discardableResult
    func end(tidy: String?) -> Int {
        let settings = settings()
        var hidden = 0
        if (tidy ?? settings.onEnd) == "hide" {
            let live = system.windows()
            let showing = Set(live.filter(\.onScreen).map(\.id))
            var hiddenApps = Set<pid_t>()
            for window in all where window.tidy && window.parked == nil && showing.contains(window.id) && !system.busy(window) {
                if hiddenApps.contains(window.pid) { hidden += 1; continue }
                if let how = park(window, mode: settings.park, live: live, keep: []) {
                    hidden += 1
                    if how == .hidden { hiddenApps.insert(window.pid) }
                }
            }
        }
        lock.withLock {
            registry.removeAll()
            tombstones.removeAll()
        }
        return hidden
    }
}

/// The real desktop: the window server's list, Accessibility for minimizing, and NSRunningApplication for hiding.
/// Public APIs only; nothing here moves a window to another Space or closes one.
final class HandsDesktopMac: HandsDesktopSystem {
    func windows() -> [HandsDesktopWindow] {
        HandsWindows.rows(CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)).compactMap { row in
            guard row[kCGWindowLayer as String] as? Int == 0, let id = row[kCGWindowNumber as String] as? Int,
                  let pid = row[kCGWindowOwnerPID as String] as? Int else { return nil }
            let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            return HandsDesktopWindow(id: CGWindowID(id), pid: pid_t(pid), bounds: bounds, onScreen: row[kCGWindowIsOnscreen as String] as? Bool ?? false)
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
            guard let element = HandsWindows.element(for: window.id, pid: window.pid) else { return false }
            if let sheets = HandsAX.attribute(element, "AXSheets") as? [AXUIElement], !sheets.isEmpty { return true }
            let app = AXUIElementCreateApplication(window.pid)
            HandsAX.setTimeout(app)
            let windows = HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            return windows.contains { HandsAX.string($0, kAXSubroleAttribute) == "AXDialog" || HandsAX.attribute($0, kAXModalAttribute) as? Bool == true }
        }
    }

    func hide(pid: pid_t) -> Bool {
        guard pid != getpid(), let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.hide()
    }

    func unhide(pid: pid_t) { NSRunningApplication(processIdentifier: pid)?.unhide() }

    func minimize(_ window: HandsAgentWindow, _ on: Bool) -> Bool {
        HandsMacExecutor.onOwner(window.pid) {
            guard let element = HandsWindows.element(for: window.id, pid: window.pid) else { return false }
            return AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, on ? kCFBooleanTrue : kCFBooleanFalse) == .success
        }
    }
}
