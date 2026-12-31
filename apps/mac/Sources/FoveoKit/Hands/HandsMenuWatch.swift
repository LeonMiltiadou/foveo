import AppKit
import ApplicationServices

/// Watches the bound app for context and pop-up menus opening and closing, so a menu Foveo opened is found
/// even where the app does not list it among its children or windows (Freeform, Catalyst apps). One
/// AXObserver per watched app, on a thread of its own with its own run loop. It also remembers where Foveo
/// last pressed and when its last step started, so a menu that opened right there, right then, is known to
/// be the plan's own.
final class HandsMenuWatch: @unchecked Sendable {
    struct PageOwner {
        let window: AXUIElement
        let page: AXUIElement
        let tab: AXUIElement?
    }

    struct Opened {
        let menu: AXUIElement
        let pid: pid_t
        let at: Date
        var owner: PageOwner?
        var updatingAddress = false

        func matches(_ other: Opened) -> Bool {
            pid == other.pid && at == other.at && CFEqual(menu, other.menu)
        }
    }

    private let lock = NSLock()
    private var observers = [pid_t: AXObserver]()
    private var opened = [Opened]()
    private var thread: Thread?
    private var runLoop: CFRunLoop?
    private let ready = DispatchSemaphore(value: 0)
    private var lastPress: (point: CGPoint, pid: pid_t, at: Date)?
    private var lastStep: (window: CGWindowID, at: Date)?

    /// Starts watching this app's menus (once per app). In-process windows are not watched: Foveo's own sample
    /// form answers Accessibility on its main thread, and the other ways of finding a menu cover it.
    func watch(_ pid: pid_t) {
        guard pid != getpid(), lock.withLock({ observers[pid] == nil }), let loop = start() else { return }
        var made: AXObserver?
        let callback: AXObserverCallback = { _, element, notification, info in
            guard let info else { return }
            let watch = Unmanaged<HandsMenuWatch>.fromOpaque(info).takeUnretainedValue()
            watch.noted(element, notification as String)
        }
        guard AXObserverCreate(pid, callback, &made) == .success, let made else { return }
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app)
        let me = Unmanaged.passUnretained(self).toOpaque()
        for name in [kAXMenuOpenedNotification, kAXMenuClosedNotification] { AXObserverAddNotification(made, app, name as CFString, me) }
        CFRunLoopAddSource(loop, AXObserverGetRunLoopSource(made), .commonModes)
        CFRunLoopWakeUp(loop)
        lock.withLock { observers[pid] = made }
    }

    /// Stops watching every app.
    func stop(forget: Bool = false) {
        let (all, loop) = lock.withLock { () -> ([AXObserver], CFRunLoop?) in
            // A subsequent look can still identify a menu left open by this plan.
            if forget { opened.removeAll(); lastPress = nil; lastStep = nil }
            defer { observers.removeAll() }
            return (Array(observers.values), runLoop)
        }
        guard let loop else { return }
        for observer in all { CFRunLoopRemoveSource(loop, AXObserverGetRunLoopSource(observer), .commonModes) }
    }

    private func start() -> CFRunLoop? {
        if let loop = lock.withLock({ runLoop }) { return loop }
        let thread = Thread { [weak self] in
            guard let self else { return }
            let loop = CFRunLoopGetCurrent()
            self.lock.withLock { self.runLoop = loop }
            // A run loop with no source returns at once: a timer far off keeps it alive.
            let keep = Timer(timeInterval: 3600, repeats: true) { _ in }
            RunLoop.current.add(keep, forMode: .common)
            self.ready.signal()
            CFRunLoopRun()
        }
        thread.name = "foveo.hands.menus"
        thread.qualityOfService = .userInitiated
        lock.withLock { self.thread = thread }
        thread.start()
        ready.wait()
        return lock.withLock { runLoop }
    }

    private func noted(_ element: AXUIElement, _ notification: String) {
        let pid = HandsAX.pid(element) ?? 0
        lock.withLock {
            opened.removeAll { CFEqual($0.menu, element) }
            if notification == kAXMenuOpenedNotification as String {
                opened.append(Opened(menu: element, pid: pid, at: Date()))
                if opened.count > 16 { opened.removeFirst(opened.count - 16) }
            }
        }
    }

    /// Foveo is about to press here (global points, top-left origin): a menu that opens next is its own.
    func notePress(_ point: CGPoint, pid: pid_t) { lock.withLock { lastPress = (point, pid, Date()) } }

    /// A step of the plan starts in this window.
    func noteStep(window: CGWindowID) { lock.withLock { lastStep = (window, Date()) } }

    /// Menus of this app the watch saw open and that are still showing, newest first.
    func menus(pid: pid_t) -> [Opened] {
        let candidates = lock.withLock { opened.filter { $0.pid == pid }.reversed() as [Opened] }
        return candidates.compactMap { entry in
            guard !HandsAX.isGone(entry.menu), let size = HandsAX.size(HandsAX.attribute(entry.menu, kAXSizeAttribute)),
                  size.width >= 1, size.height >= 1 else { return nil }
            let state = addressSuggestions(entry.menu, pid: pid)
            guard state != .passive, !HandsAX.isGone(entry.menu) else { return nil }
            var result = entry
            result.updatingAddress = state == .updating
            return result
        }
    }

    func remember(_ owner: PageOwner, for entry: Opened) {
        lock.withLock {
            guard let index = opened.firstIndex(where: entry.matches),
                  opened[index].owner == nil else { return }
            opened[index].owner = owner
        }
    }

    func stillOpen(_ entries: [Opened]) -> Bool {
        lock.withLock {
            opened.contains { current in entries.contains(where: current.matches) }
        }
    }

    /// A browser can retain the menu object and its old frame after
    /// dismissal. Never remove a subsequent opening of the same element.
    @discardableResult
    func dismissed(_ entry: Opened) -> Bool {
        lock.withLock {
            opened.removeAll(where: entry.matches)
            return !opened.contains { CFEqual($0.menu, entry.menu) }
        }
    }

    enum AddressSurface { case blocking, updating, passive }

    /// Safari sends AXMenuOpened for the address suggestions, including
    /// their image on a blank tab and scroll area on a loaded page. Require
    /// the editor in that same native toolbar to still own the keyboard.
    func addressSuggestions(_ element: AXUIElement, pid: pid_t) -> AddressSurface {
        guard HandsWindows.bundleID(pid) == "com.apple.Safari",
              let surface = HandsAX.node(element), ["AXImage", "AXScrollArea"].contains(surface.axRole),
              !surface.focusOrSelectionFailed, !surface.focused, !surface.selected,
              surface.selectedChildren.isEmpty, !surface.childrenFailed,
              let group = HandsAX.parent(element), HandsAX.string(group, kAXRoleAttribute) == "AXGroup",
              let toolbar = HandsAX.parent(group), HandsAX.string(toolbar, kAXRoleAttribute) == "AXToolbar",
              let window = HandsAX.focusedWindow(pid: pid),
              let parent = HandsAX.parent(toolbar), CFEqual(parent, window), HandsAX.belongs(element, to: window),
              let id = HandsAX.windowID(window), HandsAX.pid(element) == pid,
              let field = HandsAX.focusedElement(pid: pid), HandsAX.belongs(field, to: window),
              HandsAX.isInside(field, toolbar), let editor = HandsAX.node(field),
              editor.axRole == "AXTextField", editor.focused, !editor.secure, !editor.refuses else { return .blocking }
        if surface.axRole == "AXImage" {
            return surface.children.isEmpty && HandsAX.windowID(element) == id ? .passive : .blocking
        }
        // The suggestion list can float in a separate backing window. Use
        // the document ownership and exact toolbar ancestry above. Only a
        // single list is eligible, never an arbitrary scrollable panel.
        if surface.children.isEmpty || surface.visibleSubset { return .updating }
        guard surface.children.count == 1, let list = surface.children.first,
              HandsAX.string(list, kAXRoleAttribute) == "AXList" else { return .blocking }
        // A selected suggestion or a real command menu may consume Return.
        // Leave the notification in place on an incomplete or uncertain read.
        var captures = false, replaced = false
        let partial = HandsAX.walk(element, budget: 0.25, maxNodes: 200, strict: true, includeOffscreen: true) { item, depth, _ in
            if depth == 0 { replaced = item.children.count != 1 || !CFEqual(item.children[0], list) }
            if item.focusOrSelectionFailed || item.focused || item.selected || !item.selectedChildren.isEmpty ||
                ["AXMenu", "AXMenuItem", "AXWebArea"].contains(item.axRole) {
                captures = true
            }
            return !captures
        }
        if captures { return .blocking }
        return partial || replaced ? .updating : .passive
    }

    /// A menu the watch saw open within two seconds of a step Foveo started in this window.
    func openedByStep(_ menu: AXUIElement, window: CGWindowID) -> Bool {
        lock.withLock {
            guard let step = lastStep, step.window == window,
                  let entry = opened.first(where: { CFEqual($0.menu, menu) }) else { return false }
            let delay = entry.at.timeIntervalSince(step.at)
            return delay >= 0 && delay <= 2
        }
    }

    /// Only a pointer down from this step can anchor its context menu.
    func pressPoint(pid: pid_t, window: CGWindowID) -> CGPoint? {
        lock.withLock {
            guard let step = lastStep, step.window == window, let press = lastPress,
                  press.pid == pid, press.at >= step.at else { return nil }
            return press.point
        }
    }

    /// The menu under the point Foveo last pressed with the right button, nudged inside it (menus open with
    /// their corner at the pointer): found by asking the whole system there and walking up to the AXMenu.
    func menuAtLastPress(pid: pid_t) -> AXUIElement? {
        guard let press = lock.withLock({ lastPress }), press.pid == pid, Date().timeIntervalSince(press.at) < 30 else { return nil }
        guard var element = HandsAX.hit(at: CGPoint(x: press.point.x + 6, y: press.point.y + 6)), HandsAX.pid(element) == pid else { return nil }
        for _ in 0..<8 {
            let role = HandsAX.string(element, kAXRoleAttribute)
            if role == "AXMenu" { return element }
            if role == "AXMenuBar" || role == "AXWindow" || role == "AXApplication" { return nil }
            guard let up = HandsAX.parent(element) else { return nil }
            element = up
        }
        return nil
    }

    /// Waits up to `timeout` for a menu that was not open before (`before`) to show among `menus`, the menus
    /// that opened over the bound window (the watch's among them). A menu already open, or one whose window
    /// cannot be told, is never taken for the one a step opened. On the calling thread, never the main one.
    func waitForMenu(before: [AXUIElement], timeout: TimeInterval, menus: () -> [AXUIElement]) -> AXUIElement? {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            let found = menus().filter { menu in !before.contains { CFEqual($0, menu) } }
            if !found.isEmpty { return found.count == 1 ? found[0] : nil }
            Thread.sleep(forTimeInterval: 0.03)
        } while Date() < end
        return nil
    }
}
