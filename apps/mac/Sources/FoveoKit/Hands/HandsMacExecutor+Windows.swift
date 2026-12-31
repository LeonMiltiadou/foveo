import AppKit
import ApplicationServices

extension HandsMacExecutor {
    // MARK: Targets and binding

    /// The windows an agent may name: documents only, never an app's floating palettes or the phantom
    /// helpers it does not show to Accessibility (while the app has a document to offer instead).
    func windows() -> [HandsWindows.Info] {
        let all = allWindows()
        return HandsWindows.documents(all, kinds: HandsWindows.kinds(all))
    }

    /// Every window an agent may name: the window server's list, without the ones Foveo saw close, plus the
    /// session's windows it tucked away (a hidden app's windows are otherwise left out).
    func allWindows() -> [HandsWindows.Info] {
        var list = HandsWindows.list().filter { !desktop.isTombstone($0.id) }
        let tucked = desktop.parked.filter { window in !list.contains { $0.id == window.id } }
        guard !tucked.isEmpty else { return list }
        let ids = Set(tucked.map(\.id))
        for row in HandsWindows.rows(CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)) {
            guard let number = row[kCGWindowNumber as String] as? Int, ids.contains(CGWindowID(number)),
                  let pid = row[kCGWindowOwnerPID as String] as? Int else { continue }
            let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
            list.append(HandsWindows.Info(id: CGWindowID(number), pid: pid_t(pid), app: row[kCGWindowOwnerName as String] as? String ?? "",
                                          title: row[kCGWindowName as String] as? String ?? "", bounds: bounds, onScreen: false))
        }
        return list
    }

    /// Classifies why a window is currently off-screen (`"minimized"` vs `"other_space"`).
    /// Returns `nil` when the window is visible on screen.
    static func offScreenReason(visible: Bool, parkedAsMinimized: Bool, axMinimized: Bool?) -> String? {
        guard !visible else { return nil }
        if parkedAsMinimized || axMinimized == true { return "minimized" }
        return "other_space"
    }

    /// Exact unique `Window` menu item lookup for a window title (used by cross-Space `bringForward`).
    static func windowMenuChoice(matching title: String, in choices: [HandsNode]) -> HandsNode? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let exact = choices.filter { $0.name == title && $0.enabled }
        if exact.count == 1 { return exact.first }
        guard exact.isEmpty else { return nil }
        let trimmedMatches = choices.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed && $0.enabled
        }
        return trimmedMatches.count == 1 ? trimmedMatches.first : nil
    }

    /// Descriptive diagnostic message when an app only has off-Space windows and macOS
    /// did not switch Spaces (exported for Wave 3's `open` `new_window: true` fallback).
    static func offSpaceWindowDetail(app: String, windows: [HandsWindows.Info]) -> String {
        let count = windows.count
        let noun = count == 1 ? "1 open window" : "\(count) open windows"
        let sample = windows.first.map { info in
            let cleanTitle = info.title.isEmpty ? "" : " \"\(HandsAX.clean(info.title, 60))\""
            return " (window:\(info.id)\(cleanTitle))"
        } ?? ""
        return "\(app) has \(noun) on another desktop\(sample), and macOS did not switch Spaces (check System Settings > Desktop & Dock > When switching to an application, switch to a Space with open windows). Call open with new_window: true to open a window on this desktop."
    }

    /// Ordered steps in the public cross-Space `bringForward` escalation ladder (zero private SkyLight APIs).
    enum BringForwardStep: String, Equatable {
        case resolveAXBeforeActivate
        case axMainAndRaise
        case activateApplication
        case openApplicationSpaceSwitch
        case windowMenuFallback
    }

    /// Pure runner for the public 4-step cross-Space `bringForward` escalation ladder:
    /// 1. Resolve the AX window element BEFORE activating, then set `AXMain` + `AXRaise`.
    /// 2. Public `NSRunningApplication.activate` (with activation yield) and `NSWorkspace.openApplication`
    ///    to invoke macOS's native Space-jump policy when still off-screen.
    /// 3. Public `Window` menu fallback (`Window > <title>`) when `AXWindows` omits off-Space windows
    ///    or Finder focuses Desktop on the current Space, waiting up to 1.2s for the Space switch animation.
    static func runBringForwardLadder(
        hasInitialElement: Bool,
        windowTitle: String,
        canFocusWindow: Bool,
        isLiveExternalApp: Bool,
        allowSpaceSwitchFallback: Bool = true,
        resolveAX: () -> Bool,
        axMainAndRaise: () -> Void,
        activateApp: () -> Void,
        openAppForSpaceSwitch: () -> Void,
        pressWindowMenu: (String) -> Bool,
        isVisible: () -> Bool,
        waitVisible: (TimeInterval) -> Bool,
        allowed: () -> Bool
    ) -> (visible: Bool, steps: [BringForwardStep]) {
        var executed = [BringForwardStep]()
        guard allowed() else { return (false, executed) }

        var hasAX = hasInitialElement
        if !hasAX {
            executed.append(.resolveAXBeforeActivate)
            hasAX = resolveAX()
        }

        // Step 1: Set AXMain + AXRaise BEFORE activating the application when AX exposes the window.
        if hasAX, canFocusWindow, allowed() {
            executed.append(.axMainAndRaise)
            axMainAndRaise()
        }

        // Step 2a: Yield activation cleanly and activate the target application.
        if isLiveExternalApp, allowed() {
            executed.append(.activateApplication)
            activateApp()
            if !hasAX, allowed() {
                hasAX = resolveAX()
            }
            if hasAX, canFocusWindow, allowed() {
                axMainAndRaise()
            }
            if waitVisible(allowSpaceSwitchFallback ? 0.35 : 1.5) { return (true, executed) }
        } else {
            if waitVisible(1.5) { return (true, executed) }
            return (isVisible(), executed)
        }

        guard allowSpaceSwitchFallback else { return (isVisible(), executed) }

        // Step 2b: Invoke NSWorkspace.openApplication (activates = true) for native Space switching.
        if allowed(), !isVisible() {
            executed.append(.openApplicationSpaceSwitch)
            openAppForSpaceSwitch()
            if waitVisible(0.45) { return (true, executed) }
        }

        // Step 3: Public Window menu fallback (handles AXWindows omitting off-Space windows and
        // Finder's Desktop-on-every-Space trap). Waits up to 1.2s for macOS Space-switch animation.
        let trimmedTitle = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if allowed(), !isVisible(), !trimmedTitle.isEmpty {
            executed.append(.windowMenuFallback)
            if pressWindowMenu(windowTitle) {
                if waitVisible(1.2) { return (true, executed) }
            }
        }

        if allowed(), waitVisible(0.3) { return (true, executed) }
        return (isVisible(), executed)
    }

    func targets() -> [JSONObject] {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let chrome = chromeHands
        let displays = desktop.system.displays()
        let trusted = AXIsProcessTrusted()
        var seenFront = false
        return windows().compactMap { info -> JSONObject? in
            guard HandsGuard.stop(pid: info.pid, window: info.id, title: info.title, chromeHands: chrome) == nil else { return nil }
            let visible = info.onScreen && HandsDesktop.display(of: info.bounds, in: displays) != nil
            var target: JSONObject = ["id": "window:\(info.id)", "surface": "mac", "app": String(info.app.prefix(200)), "on_screen": visible,
                                      "width": Int(info.bounds.width.rounded()), "height": Int(info.bounds.height.rounded())]
            if !info.title.isEmpty { target["title"] = String(info.title.prefix(300)) }
            if visible, info.pid == front, !seenFront { target["active"] = true; seenFront = true }
            let agent = desktop.window(info.id).flatMap { $0.pid == info.pid ? $0 : nil }
            if let agent {
                target["agent"] = agent.origin.rawValue
                if let parked = agent.parked { target["parked"] = parked.rawValue }
            }
            if !visible {
                let parkedMinimized = agent?.parked == .minimized
                let axMinimized: Bool? = (!parkedMinimized && trusted)
                    ? Self.onOwner(info.pid) {
                        HandsWindows.element(for: info.id, pid: info.pid)
                            .flatMap { HandsAX.attribute($0, kAXMinimizedAttribute) as? Bool }
                    }
                    : nil
                if let reason = Self.offScreenReason(visible: false, parkedAsMinimized: parkedMinimized, axMinimized: axMinimized) {
                    target["off_screen_reason"] = reason
                }
            }
            return target
        }.prefix(200).map { $0 }
    }

    func ownsTarget(_ target: String) -> Bool {
        if targets().contains(where: { $0.string("id") == target }) { return true }
        guard target.hasPrefix("window:"), let number = UInt32(target.dropFirst(7)) else { return false }
        let all = allWindows()
        let info: HandsWindows.Info
        if let listed = all.first(where: { $0.id == number }) {
            info = listed
        } else {
            let onScreen = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            guard let modal = HandsWindows.modalInfo(id: number, in: onScreen) else { return false }
            info = modal
        }
        guard HandsGuard.stop(pid: info.pid, window: info.id, title: info.title, chromeHands: chromeHands) == nil else {
            return false
        }
        if HandsWindows.isPanelService(bundle: HandsWindows.bundleID(info.pid)) { return true }
        return Self.onOwner(info.pid) {
            if HandsWindows.sheets(info.pid)[info.id] != nil { return true }
            if let focused = HandsAX.focusedWindow(pid: info.pid),
               HandsAX.windowID(focused) == info.id, HandsAX.pid(focused) == info.pid {
                return true
            }
            return false
        }
    }

    struct Bound {
        let id: CGWindowID
        let pid: pid_t
        let window: AXUIElement
        let app: String
        let bundle: String
        var title: String
        var panel: SavePanel?
        var attachedSheet: AttachedSheet?
        var binding: JSONObject { ["surface": "mac", "app": String(app.prefix(200)), "bundle": bundle, "window": Int(id)] }
    }

    /// A plan that starts with no window: target "mac", or no target and an open first. Its open binds it.
    static func startsUnbound(_ plan: JSONObject) -> Bool {
        let target = plan["target"] as? String
        return target == "mac" || (target == nil && (plan["steps"] as? [JSONObject])?.first?.string("do") == "open")
    }

    /// Verbs that need no window: open, and a wait that only waits.
    static func needsWindow(_ step: JSONObject) -> Bool {
        switch step.string("do") {
        case "open": return false
        case "wait": return step["until"] != nil || step["gone"] != nil
        default: return true
        }
    }

    static let pointerVerbs: Set<String> = ["click_at", "drag", "stroke"]

    /// The window a target names, or the front window. A window on another Space is brought forward first
    /// only for a run. Neither a look nor a preview moves windows.
    func bind(_ target: String?, bringForward: Bool, reading: Bool = false, keyboardOnly: Bool = false, allowed: () -> Bool = { true }) throws -> Bound {
        let windows = allWindows()
        let chrome = chromeHands
        let info: HandsWindows.Info
        if let target, target != "mac" {
            guard target.hasPrefix("window:"), let number = UInt32(target.dropFirst(7)) else { throw Failure(code: "window_closed") }
            if let found = windows.first(where: { $0.id == number }) {
                info = found
            } else {
                let onScreen = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
                guard let modal = HandsWindows.modalInfo(id: number, in: onScreen) else { throw Failure(code: "window_closed") }
                info = modal
            }
        } else {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            // The front document window, never a palette floating over it.
            let usable = HandsWindows.documents(windows, kinds: HandsWindows.kinds(windows))
                .filter { $0.onScreen && HandsGuard.stop(pid: $0.pid, window: $0.id, title: $0.title, chromeHands: chrome) == nil }
            guard let found = usable.first(where: { $0.pid == front }) ?? usable.first else { throw Failure(code: "no_window") }
            info = found
        }
        // Use the same application identity for the safety checks and the
        // keyboard route. A fresh lookup can omit the bundle during navigation.
        let initialApp = NSRunningApplication(processIdentifier: info.pid)
        let initialBundle = initialApp?.bundleIdentifier ?? ""
        if let stop = HandsGuard.stop(bundle: initialBundle, own: info.pid == getpid(), window: info.id,
                                      title: info.title, chromeHands: chrome) { throw Failure(code: stop.rawValue) }
        // A window the session tucked away comes back before anything else (a preview never moves anything).
        let parked = desktop.window(info.id).flatMap { $0.pid == info.pid && $0.tidy ? $0 : nil }
        if reading, !bringForward, parked?.parked != nil, !info.onScreen {
            throw Failure(code: "window_parked")
        }
        let minimized = parked?.parked == .minimized ? parked?.minimizedElement : nil
        let needsRestore = !info.onScreen || minimized != nil
        // Resolve the AX window element BEFORE activating even for off-Space windows (not only
        // minimized ones) so Step 1 can set AXMain + AXRaise prior to app activation.
        let preElement: AXUIElement? = {
            if let minimized { return minimized }
            guard needsRestore, bringForward, allowed() else { return nil }
            return Self.onOwner(info.pid) { HandsWindows.element(for: info.id, pid: info.pid) }
        }()
        let activated = needsRestore && bringForward && activateWindow(
            pid: info.pid, window: info.id, element: preElement, title: info.title, allowed: allowed
        )
        if bringForward, needsRestore, !activated, parked?.parked != nil, allowed() {
            throw Failure(code: "window_parked")
        }
        // A preview changes nothing, so it never switches an app's page accessibility on.
        let readingPage = (bringForward || (reading && info.onScreen)) && allowed()
        if readingPage { wake(info.pid) }
        let found: (AXUIElement, String)? = Self.onOwner(info.pid) {
            let listed = HandsWindows.element(for: info.id, pid: info.pid)
            if let minimized, let listed, !CFEqual(minimized, listed) { return nil }
            guard let element = listed ?? minimized, HandsAX.pid(element) == info.pid,
                  HandsAX.windowID(element) == info.id else { return nil }
            HandsAX.setTimeout(element)
            return (element, HandsAX.string(element, kAXTitleAttribute) ?? info.title)
        }
        // The app may already be awake while a new tab or window still has no renderer tree.
        if readingPage, let (element, _) = found,
           isChromium(info.pid) || Self.webBrowsers.contains(HandsWindows.bundleID(info.pid)) {
            // The address bar on a blank tab is ready before any web page.
            // Avoid waiting on a renderer that this keyboard plan never uses.
            let inToolbar = keyboardOnly && HandsAX.focusedElement(pid: info.pid).flatMap { HandsAX.node($0) }.map {
                $0.focused && HandsAX.belongs($0.element, to: element) && Self.browserToolbar($0, bundle: HandsWindows.bundleID(info.pid))
            } == true
            if !inToolbar { waitForWebArea(element, pid: info.pid, allowed: allowed) }
        }
        guard let (element, title) = found else {
            if minimized != nil { throw Failure(code: "window_parked") }
            if HandsWindows.presence(info.id, pid: info.pid) == false {
                desktop.tombstone(info.id)
                throw Failure(code: "window_closed")
            }
            guard Self.onOwner(info.pid, { HandsWindows.respondingWindows(info.pid) != nil }) else {
                throw Failure(code: "app_not_responding")
            }
            guard !info.onScreen else { throw Failure(code: "unsupported") }
            // WindowServer can briefly omit a browser during handback. An
            // inaccessible window alone does not establish a Space change.
            if NSRunningApplication(processIdentifier: info.pid)?.isHidden == true {
                throw Failure(code: "app_hidden")
            }
            throw Failure(code: "window_not_visible")
        }
        let app = NSRunningApplication(processIdentifier: info.pid)
        let currentBundle = app?.bundleIdentifier ?? ""
        guard initialApp?.isTerminated != true, app?.isTerminated != true,
              initialBundle.isEmpty || currentBundle.isEmpty || currentBundle == initialBundle else {
            throw Failure(code: "window_changed")
        }
        let bundle = currentBundle.isEmpty ? initialBundle : currentBundle
        if let stop = HandsGuard.stop(bundle: bundle, own: info.pid == getpid(), window: info.id,
                                      title: title, chromeHands: chrome) { throw Failure(code: stop.rawValue) }
        if !info.onScreen, bringForward, !windowIsVisible(info.id, pid: info.pid) {
            _ = activateWindow(pid: info.pid, window: info.id, element: element, title: title.isEmpty ? info.title : title, allowed: allowed)
        }
        if bringForward, desktop.window(info.id)?.parked != nil, windowIsVisible(info.id, pid: info.pid) {
            desktop.shown(info.id)
        }
        return Bound(id: info.id, pid: info.pid, window: element, app: app?.localizedName ?? info.app,
                     bundle: bundle, title: title)
    }

    func windowIsVisible(_ id: CGWindowID, pid: pid_t) -> Bool {
        if HandsWindows.list().contains(where: { $0.id == id && $0.pid == pid && $0.onScreen }) { return true }
        let onScreen = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        return HandsWindows.modalInfo(id: id, pid: pid, in: onScreen) != nil
    }

    /// The one way a window comes forward, for an open, a bind and a window the session tucked away: back from
    /// hidden or minimized, its app activated, the window raised and made main (so macOS switches to its
    /// Space), then a short wait for it to show. Never in tests or Foveo Dev (no live input): nothing there
    /// may take focus.
    @discardableResult
    func activateWindow(pid: pid_t, window: CGWindowID, element: AXUIElement?, title: String? = nil, allowed: () -> Bool = { true }) -> Bool {
        // A Stop (or Pause) that already landed means nothing comes forward.
        guard allowed() else { return false }
        if tidies, let entry = desktop.window(window), entry.pid == pid, entry.parked != nil {
            HandsSynthetic.lastActivation.value = HandsClockNs.now()
            return desktop.unpark(window, reserve: true) { restored in
                guard restored.pid == pid, restored.id == window else { return false }
                return bringForward(pid: pid, window: window, element: restored.minimizedElement ?? element, title: title, allowed: allowed)
            }
        }
        return liveInput && bringForward(pid: pid, window: window, element: element, title: title, allowed: allowed)
    }

    func bringForward(pid: pid_t, window: CGWindowID, element: AXUIElement?, title: String? = nil, restoreMinimized: Bool = true, allowed: () -> Bool) -> Bool {
        guard allowed() else { return false }
        var axElement = element
        let isExternal = liveInput && pid != getpid()
        let canFocusWindow = canFocus(pid, window)

        if isExternal {
            HandsSynthetic.lastActivation.value = HandsClockNs.now()
            if !restoreMinimized, let el = axElement {
                // Select the exact document before activating a multi-window
                // app. Never raise an arbitrary sibling if selection fails.
                func selected() -> Bool {
                    guard let current = HandsAX.focusedWindow(pid: pid) else { return false }
                    if HandsAX.windowID(current) == window && CFEqual(current, el) { return true }
                    if HandsAX.string(el, kAXRoleAttribute) == "AXSheet",
                       HandsWindows.sheetElements(of: current).contains(where: { CFEqual($0, el) }) {
                        return true
                    }
                    return false
                }
                if !selected() {
                    guard allowed(), HandsAX.windowID(el) == window else { return false }
                    let elementRole = HandsAX.string(el, kAXRoleAttribute) ?? ""
                    let elementSubrole = HandsAX.string(el, kAXSubroleAttribute) ?? ""
                    let isSheetOrChildDialog = elementRole == "AXSheet"
                        || ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow"].contains(elementSubrole)
                    let mainTarget: AXUIElement = {
                        if elementRole == "AXSheet",
                           let parent = HandsAX.related(el, kAXWindowAttribute) ?? HandsAX.parent(el),
                           HandsAX.string(parent, kAXRoleAttribute) == "AXWindow" {
                            return parent
                        }
                        return el
                    }()
                    let result = AXUIElementSetAttributeValue(mainTarget, kAXMainAttribute as CFString, kCFBooleanTrue)
                    let singleWindow = HandsWindows.list().filter { $0.pid == pid && $0.onScreen }.count <= 1
                    let isMain = HandsAX.attribute(AXUIElementCreateApplication(pid), kAXMainWindowAttribute)
                        .map { CFGetTypeID($0 as CFTypeRef) == AXUIElementGetTypeID() && (CFEqual($0 as! AXUIElement, el) || CFEqual($0 as! AXUIElement, mainTarget)) } == true
                    guard result == .success || selected() || singleWindow || isMain || isSheetOrChildDialog else { return false }
                }
            }
        }

        let resolvedTitle: String = {
            guard isExternal && restoreMinimized else { return title ?? "" }
            if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return title }
            if let el = axElement,
               let axTitle = Self.onOwner(pid, { HandsAX.string(el, kAXTitleAttribute) }),
               !axTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return axTitle
            }
            return HandsWindows.list().first(where: { $0.id == window && $0.pid == pid })?.title ?? ""
        }()

        func waitUntilVisible(_ seconds: TimeInterval) -> Bool {
            if windowIsVisible(window, pid: pid) { return true }
            let end = Date().addingTimeInterval(seconds)
            while Date() < end && allowed() {
                if windowIsVisible(window, pid: pid) { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return windowIsVisible(window, pid: pid)
        }

        let outcome = Self.runBringForwardLadder(
            hasInitialElement: axElement != nil,
            windowTitle: resolvedTitle,
            canFocusWindow: canFocusWindow,
            isLiveExternalApp: isExternal,
            allowSpaceSwitchFallback: restoreMinimized,
            resolveAX: {
                guard allowed() else { return false }
                if let resolved = Self.onOwner(pid, { HandsWindows.element(for: window, pid: pid) }) {
                    axElement = resolved
                    return true
                }
                return false
            },
            axMainAndRaise: {
                guard let el = axElement, allowed() else { return }
                Self.onOwner(pid) {
                    guard allowed(), HandsAX.windowID(el) == window else { return }
                    // A minimized window comes back first; activating its app never does that by itself.
                    if restoreMinimized, HandsAX.attribute(el, kAXMinimizedAttribute) as? Bool == true {
                        AXUIElementSetAttributeValue(el, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    }
                    guard allowed() else { return }
                    AXUIElementSetAttributeValue(el, kAXMainAttribute as CFString, kCFBooleanTrue)
                    guard allowed() else { return }
                    _ = AXUIElementPerformAction(el, kAXRaiseAction as CFString)
                }
            },
            activateApp: {
                guard allowed() else { return }
                HandsSynthetic.lastActivation.value = HandsClockNs.now()
                _ = Self.onMain(timeout: 0.15) {
                    if let running = NSRunningApplication(processIdentifier: pid) {
                        NSApp?.yieldActivation(to: running)
                    }
                }
                NSRunningApplication(processIdentifier: pid)?.activate(options: [.activateAllWindows])
            },
            openAppForSpaceSwitch: {
                guard allowed(), let bundleURL = NSRunningApplication(processIdentifier: pid)?.bundleURL else { return }
                HandsSynthetic.lastActivation.value = HandsClockNs.now()
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = true
                configuration.addsToRecentItems = false
                configuration.createsNewApplicationInstance = false
                NSWorkspace.shared.openApplication(at: bundleURL, configuration: configuration, completionHandler: nil)
            },
            pressWindowMenu: { matchTitle in
                guard allowed() else { return false }
                return Self.onOwner(pid) {
                    guard allowed(),
                          case .success(let choices) = HandsApplicationMenu.choices(pid: pid, path: ["Window"]),
                          let item = Self.windowMenuChoice(matching: matchTitle, in: choices) else {
                        return false
                    }
                    return HandsAX.performActionResult(
                        item.element,
                        kAXPressAction as CFString,
                        timeout: 1.5,
                        abort: { !allowed() }
                    ).mayHaveActed
                }
            },
            isVisible: { windowIsVisible(window, pid: pid) },
            waitVisible: waitUntilVisible,
            allowed: allowed
        )

        if outcome.visible, isExternal, canFocusWindow, allowed() {
            let liveEl = axElement ?? Self.onOwner(pid) { HandsWindows.element(for: window, pid: pid) }
            if let liveEl {
                Self.onOwner(pid) {
                    guard allowed(), HandsAX.windowID(liveEl) == window else { return }
                    _ = AXUIElementPerformAction(liveEl, kAXRaiseAction as CFString)
                    AXUIElementSetAttributeValue(liveEl, kAXMainAttribute as CFString, kCFBooleanTrue)
                }
            }
        }
        return outcome.visible
    }

    /// Chords that close the front window or quit its app (quitting still asks first), and the Close button.
    static let closeChords = Set(["Meta+w", "Meta+Shift+w", "Meta+Alt+w", "Meta+q"].map(HandsRules.chord))

    static func closes(_ step: JSONObject, _ node: HandsNode?) -> Bool {
        switch step.string("do") {
        case "key": return closeChords.contains(HandsRules.chord(step.string("key")))
        case "press":
            guard let node, node.subrole == "AXCloseButton" else { return false }
            return node.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "clear"
        default: return false
        }
    }

    /// A window a step brought up joins the session: launched when its app was not running before the plan
    /// opened it, opened when it is new, and the person's own (borrowed) when it was already there.
    func registerOpened(_ window: Bound, step: JSONObject, before: Set<CGWindowID>, opening: HandsApps.Found?) {
        let origin: HandsAgentWindow.Origin
        if step.string("do") == "open" {
            let (launched, existed) = stateLock.withLock { (openedFresh[window.pid] ?? false, openedBefore.contains(window.id)) }
            origin = existed ? .borrowed : (launched ? .launched : .opened)
        } else {
            origin = before.contains(window.id) ? .borrowed : .opened
        }
        desktop.register(window.id, pid: window.pid, bundle: window.bundle, origin: origin)
        // A single launch may show multiple documents. Only include windows of the
        // just-launched process, observed during this open, never later arrivals.
        if origin == .launched, gate.isRunning, !gate.recentInput {
            let existing = stateLock.withLock { openedBefore }
            let documents = HandsWindows.list().filter { $0.pid == window.pid && $0.id != window.id && !existing.contains($0.id) && $0.onScreen }
            if !documents.isEmpty {
                let roles = Self.onOwner(window.pid) { HandsWindows.subroles(window.pid) }
                for info in documents where roles[info.id] == "AXStandardWindow" && gate.isRunning && !gate.recentInput {
                    guard HandsGuard.stop(pid: info.pid, window: info.id, title: info.title, chromeHands: chromeHands) == nil else { continue }
                    desktop.register(info.id, pid: info.pid, bundle: window.bundle, origin: .launched)
                }
                desktop.used(window.id)
            }
        }
    }

    /// Before the pointer moves: the bar glides clear of what it will touch, the gate learns where the bar went,
    /// and the glide settles (at most a quarter second). A main thread too busy to answer leaves the bar where
    /// the gate already has it, and the occlusion check uses that.
    func clearPath(_ keepOut: [CGRect]) {
        let before = gate.pillFrame
        guard let after = Self.onMain(timeout: 0.5, { [weak self] in self?.session?.clearPath(keepOut) }) else { return }
        gate.setPill(after)
        if after != before, after != nil { Thread.sleep(forTimeInterval: 0.25) }
    }

    /// For an app open, prefer the focused document. A floating panel or the
    /// previous key window can still lead the window server's stacking order.
    /// URL opens instead need evidence of a new window or changed title.
    func frontWindow(of pids: Set<pid_t>, before: [CGWindowID: String?]?, existing: Set<CGWindowID>? = nil,
                     activateIfNeeded: Bool = false, timeout: TimeInterval) throws -> (bound: Bound, confirmed: Bool)? {
        let end = Date().addingTimeInterval(timeout)
        var fallback: Bound?
        var nudgedActivation = false
        while gate.isRunning && !gate.recentInput {
            let frontApp = NSWorkspace.shared.frontmostApplication
            let frontmost = frontApp?.processIdentifier
            var candidates = try openCandidates(pids)
            var focused: AXUIElement?
            let openedPID = frontmost.flatMap { pids.contains($0) ? $0 : nil } ?? (pids.count == 1 ? pids.first : nil)
            if before == nil, let pid = openedPID {
                let active = Self.onOwner(pid) {
                    HandsAX.focusedWindow(pid: pid).flatMap { element in
                        HandsAX.windowID(element).map { (id: $0, element: element) }
                    }
                }
                if let active, let match = candidates.first(where: { $0.pid == pid && $0.id == active.id }) {
                    candidates = [match]
                    focused = active.element
                }
            }
            for info in candidates {
                guard let bound = try? bind("window:\(info.id)", bringForward: false) else { continue }
                if let focused {
                    // Do not keep a stale fallback if focus changed during binding.
                    guard CFEqual(focused, bound.window), Self.onOwner(bound.pid, {
                        HandsAX.focusedWindow(pid: bound.pid).map { CFEqual($0, focused) } == true
                    }) else { continue }
                }
                fallback = fallback ?? bound
                let confirmed: Bool
                if let before {
                    // New since the open, or a window whose known title changed. A window that existed with
                    // no readable title stays unconfirmed.
                    let now: String? = Self.onOwner(bound.pid) { HandsAX.string(bound.window, kAXTitleAttribute) }
                    let front = frontmost == bound.pid
                    switch before[info.id] {
                    case .none: confirmed = front
                    case .some(.none): confirmed = false
                    case .some(.some(let title)): confirmed = front && now != nil && now != title
                    }
                } else {
                    if activateIfNeeded, !nudgedActivation, liveInput, frontmost != bound.pid,
                       HandsGuard.stop(app: frontApp?.bundleIdentifier ?? "") == nil {
                        nudgedActivation = true
                        _ = bringForward(pid: bound.pid, window: bound.id, element: bound.window, restoreMinimized: false,
                                         allowed: { [gate] in gate.isRunning && !gate.recentInput })
                    }
                    let frontNow = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let isMain: Bool = Self.onOwner(bound.pid) {
                        let app = AXUIElementCreateApplication(bound.pid)
                        HandsAX.setTimeout(app)
                        return HandsAX.related(app, kAXMainWindowAttribute).map { CFEqual($0, bound.window) } == true
                    }
                    let isFreshVisible = existing.map { !$0.contains(bound.id) } == true && windowIsVisible(bound.id, pid: bound.pid)
                    confirmed = (frontNow == bound.pid && (focused != nil || candidates.count == 1 || isMain)) || isFreshVisible
                }
                if confirmed { return (bound, true) }
            }
            if Date() >= end { break }
            Thread.sleep(forTimeInterval: 0.1)
            fallback = nil
        }
        return fallback.map { ($0, false) }
    }

    /// A new document window of the same app that came up within about a second of `closed` going away, if
    /// Foveo may use it. Never another app's window, and never one that was already there.
    func replacement(for closed: Bound, before: Set<CGWindowID>, timeout: TimeInterval = 1.0) -> Bound? {
        let end = Date().addingTimeInterval(timeout)
        repeat {
            let fresh = HandsWindows.list().filter { $0.pid == closed.pid && $0.onScreen && !before.contains($0.id) && $0.id != closed.id }
            // Asked of Accessibility for each new window: a lone titled palette would otherwise pass for a document.
            let subroles = fresh.isEmpty ? [:] : Self.onOwner(closed.pid) { HandsWindows.subroles(closed.pid) }
            for info in fresh where HandsWindows.documentSubroles.contains(subroles[info.id] ?? "") {
                if let bound = try? bind("window:\(info.id)", bringForward: false) { return bound }
            }
            guard gate.isRunning else { return nil }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < end
        return nil
    }

    /// The window's frame in global display points (top-left origin, as CGEvent uses), while it is on screen.
    func windowFrame(_ bound: Bound) -> CGRect? {
        if let listed = HandsWindows.list().first(where: { $0.id == bound.id && $0.pid == bound.pid && $0.onScreen })?.bounds {
            return listed
        }
        let onScreen = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        return HandsWindows.modalInfo(id: bound.id, pid: bound.pid, in: onScreen)?.bounds
    }

    /// AX frames are top-left origin; windows are placed bottom-left. Same display arrangement.
    static func cocoa(_ frame: CGRect) -> CGRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }

    func gone(_ bound: Bound) -> Bool { Self.onOwner(bound.pid) { HandsAX.isGone(bound.window) } }

    /// A closed panel can still be cached by the window server. Check both identities.
    func closed(_ bound: Bound) -> Bool {
        if HandsWindows.list().contains(where: { $0.id == bound.id && $0.pid == bound.pid && $0.onScreen }) { return false }
        guard let present = HandsWindows.presence(bound.id, pid: bound.pid) else { return false }
        if !present { return true }
        // A reusable panel may be ordered out but still have a WindowServer record.
        // A minimized or stalled window must not count as a successful close.
        return Self.onOwner(bound.pid) {
            if let focused = HandsAX.focusedWindow(pid: bound.pid),
               CFEqual(focused, bound.window) || HandsAX.windowID(focused) == bound.id {
                return false
            }
            guard let windows = HandsWindows.respondingWindows(bound.pid) else { return false }
            return !windows.contains { CFEqual($0, bound.window) || HandsAX.windowID($0) == bound.id }
        }
    }

    /// A step meant to close its window: an app closes it a moment after the key or press lands.
    func closes(_ bound: Bound, within seconds: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, gate.isRunning {
            Thread.sleep(forTimeInterval: 0.05)
            if closed(bound) { return true }
        }
        return false
    }

    func modalCount(_ bound: Bound) -> Int { Self.onOwner(bound.pid) { modalCountNow(bound) } }

    private func modalCountNow(_ bound: Bound) -> Int {
        let sheets = HandsWindows.sheetElements(of: bound.window).count
        let app = AXUIElementCreateApplication(bound.pid)
        HandsAX.setTimeout(app)
        let overlays = bound.pid == getpid() ? HandsHUD.activeOverlayWindowIDs() : []
        let dialogs = (HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).filter {
            if !overlays.isEmpty, let id = HandsAX.windowID($0), overlays.contains(id) { return false }
            let subrole = HandsAX.string($0, kAXSubroleAttribute) ?? ""
            return subrole == "AXDialog" || subrole == "AXSystemDialog"
        }.count
        return sheets + dialogs
    }
}
