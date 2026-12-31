import AppKit
import ApplicationServices

extension HandsMacExecutor {
    static let manualAccessibility = "AXManualAccessibility"

    /// A Chromium browser (Chrome, Dia, Arc, Edge, Brave, Vivaldi, Opera) or an Electron app: one that builds its
    /// page accessibility only when asked. Told by what it ships, never by a list of bundle ids: Electron's
    /// framework, or any framework holding a renderer helper app (Versions/*/Helpers/* Helper (Renderer).app).
    static func isChromiumShell(_ bundleURL: URL, fileManager: FileManager = .default) -> Bool {
        let frameworks = bundleURL.appendingPathComponent("Contents/Frameworks")
        if fileManager.fileExists(atPath: frameworks.appendingPathComponent("Electron Framework.framework").path) { return true }
        let list = { (url: URL) in (try? fileManager.contentsOfDirectory(atPath: url.path)) ?? [] }
        for framework in list(frameworks) where framework.hasSuffix("Framework.framework") {
            let versions = frameworks.appendingPathComponent(framework).appendingPathComponent("Versions")
            for version in list(versions) where version != "Current" {
                let helpers = versions.appendingPathComponent(version).appendingPathComponent("Helpers")
                if list(helpers).contains(where: { $0.hasSuffix("Helper (Renderer).app") }) { return true }
            }
        }
        return false
    }

    /// The first time an agent looks at or acts in a Chromium shell's window this session: AXManualAccessibility
    /// on for that app, so its page shows to Accessibility. Never `AXEnhancedUserInterface` (it breaks window
    /// managers and animations). An app where it is already on is left alone, and never switched off later.
    /// True when Foveo switched it on just now.
    @discardableResult
    func wake(_ pid: pid_t) -> Bool {
        chromiumLock.lock()
        defer { chromiumLock.unlock() }
        guard pid != getpid(), stateLock.withLock({ () -> Bool in
            guard chromiumChecked[pid] == nil else { return false }
            chromiumChecked[pid] = false
            return true
        }) else { return false }
        guard let appInfo = NSRunningApplication(processIdentifier: pid),
              HandsWindows.browsers.contains(appInfo.bundleIdentifier ?? "") ||
              appInfo.bundleURL.map({ Self.isChromiumShell($0) }) == true else { return false }
        stateLock.withLock { chromiumChecked[pid] = true }
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app, HandsAX.wakeTimeout)
        // Stock Chromium requests native AX when a reader asks for the application's role.
        _ = HandsAX.string(app, kAXRoleAttribute)
        if (HandsAX.attribute(app, Self.manualAccessibility) as? Bool) == true { return false }
        guard AXUIElementSetAttributeValue(app, Self.manualAccessibility as CFString, kCFBooleanTrue) == .success else { return false }
        stateLock.withLock { chromiumWoken[pid] = Date() }
        Log.app.notice("hands.chromium.on")
        return true
    }

    /// This session found the app to be a Chromium browser or an Electron app.
    func isChromium(_ pid: pid_t) -> Bool { stateLock.withLock { chromiumChecked[pid] == true } }

    /// Chromium enables basic web accessibility when its contents view's role
    /// is read. Ask explicitly, then read fresh descendants in the bound window.
    /// A bare AXWebArea can appear before the page it represents.
    func waitForWebArea(_ window: AXUIElement, pid: pid_t, allowed: () -> Bool) {
        let until = ProcessInfo.processInfo.systemUptime + 2.0
        let chromium = isChromium(pid)
        if chromium {
            let app = AXUIElementCreateApplication(pid)
            HandsAX.setTimeout(app)
            _ = HandsAX.string(app, kAXRoleAttribute)
        }
        while allowed() {
            var ready = false
            HandsAX.walk(window, budget: 0.14, maxNodes: 1000, includeOffscreen: true) { node, _, _ in
                if ready { return false }
                if chromium, node.axRole == "AXScrollArea" { _ = HandsAX.string(node.element, kAXRoleAttribute) }
                if node.axRole == "AXWebArea" {
                    let hidden = HandsAX.attribute(node.element, "AXHidden") as? Bool == true
                    let emptyFrame = node.frame.map { $0.width < 1 || $0.height < 1 } ?? false
                    if !hidden && !emptyFrame,
                       !node.children.isEmpty && HandsAX.attribute(node.element, "AXLoaded") as? Bool != false {
                        ready = true
                    }
                    return false
                }
                // A large toolbar or tab strip cannot contain the active page.
                return node.axRole != "AXToolbar"
            }
            if ready || ProcessInfo.processInfo.systemUptime >= until { return }
            Thread.sleep(forTimeInterval: 0.04)
        }
    }

    /// The session ended: AXManualAccessibility off again in every app Foveo switched it on in (an app that
    /// ignores the reset keeps it until it quits). Apps something else switched on were never listed.
    func sleepChromium() {
        chromiumLock.lock()
        defer { chromiumLock.unlock() }
        let woken = stateLock.withLock { () -> [pid_t] in
            defer { chromiumWoken.removeAll(); chromiumChecked.removeAll() }
            return Array(chromiumWoken.keys)
        }
        for pid in woken where NSRunningApplication(processIdentifier: pid) != nil {
            let app = AXUIElementCreateApplication(pid)
            HandsAX.setTimeout(app, HandsAX.wakeTimeout)
            AXUIElementSetAttributeValue(app, Self.manualAccessibility as CFString, kCFBooleanFalse)
        }
        if !woken.isEmpty { Log.app.notice("hands.chromium.off") }
    }

    /// Browser UI only. Never count tabs rendered by a page or infer a new
    /// tab from a changed title, a moved caret or the number of app windows.
    struct BrowserTabs {
        typealias Element = HandsRefs.AXElementKey
        let members: Set<Element>
        let selected: Element?
        let safariGroup: Element?

        static func read(_ bound: Bound) -> BrowserTabs? {
            var members = Set<Element>()
            var active = Set<Element>()
            var groups = [HandsNode]()
            var tabContainerFailed = false
            let safari = bound.bundle == "com.apple.Safari"
            let walk = HandsAX.walkDetailed(bound.window, budget: 0.6, maxNodes: 2000, strict: true, includeOffscreen: true) { item, depth, _ in
                if ["AXWebArea", "AXSheet", "AXMenu", "AXPopover", "AXCollectionView"].contains(item.axRole) { return false }
                if item.childrenFailed,
                   depth == 0 || ["AXTabGroup", "AXTabList", "AXToolbar"].contains(item.axRole) || item.role == "tab" {
                    tabContainerFailed = true
                }
                if item.axRole == "AXTabGroup" { groups.append(item) }
                guard item.role == "tab" else { return true }
                let key = Element(element: item.element)
                members.insert(key)
                if item.selected { active.insert(key) }
                return false
            }
            guard !walk.capped, !tabContainerFailed else { return nil }
            if !safari, walk.unreadable { return nil }
            // Safari hides the buttons for a single page. With two tabs the
            // native buttons are outside the group. The group can contain
            // the loaded page and chrome alongside the tab buttons.
            var group: Element?
            if safari {
                if groups.count == 1, let strip = groups.first, !strip.visibleSubset, !strip.childrenFailed {
                    if members.isEmpty, !walk.unreadable, strip.children.count == 1 {
                        return BrowserTabs(members: [], selected: nil, safariGroup: Element(element: strip.element))
                    }
                    if members.count == 2, active.count == 1, strip.children.count >= 1 {
                        group = Element(element: strip.element)
                    }
                } else if walk.unreadable {
                    return nil
                }
            }
            guard active.count == 1, let selected = active.first else { return nil }
            return BrowserTabs(members: members, selected: selected, safariGroup: group)
        }

        func confirms(_ after: BrowserTabs, opening: Bool) -> Bool {
            let larger = opening ? after : self
            let smaller = opening ? self : after
            guard let selected = larger.selected else { return false }
            if smaller.members.isEmpty {
                guard let group = smaller.safariGroup else { return false }
                return larger.safariGroup == group && larger.members.count == 2
            }
            return larger.members.count == smaller.members.count + 1 &&
                larger.members.subtracting([selected]) == smaller.members
        }
    }

    func tabResult(_ bound: Bound, opening: Bool, before: BrowserTabs?, previous: AXUIElement) -> Outcome {
        var result = Outcome(effect: "sent", verification: "dispatch_only", focus: previous)
        let end = ProcessInfo.processInfo.systemUptime + 2.5
        let stamp = gate.inputStamp
        repeat {
            guard gate.isRunning, !gate.recentInput, gate.inputStamp == stamp,
                  frontmostMatches(bound) else { break }
            if bound.panel != nil || bound.attachedSheet != nil {
                guard keyboardWindow(bound) else { break }
            } else {
                guard HandsWindows.sheetElements(of: bound.window).isEmpty else { break }
                // The focused window may briefly be unreadable while a tab
                // attaches. A different window is a definite ownership change.
                guard let focused = HandsAX.focusedWindow(pid: bound.pid) else {
                    Thread.sleep(forTimeInterval: 0.04)
                    continue
                }
                guard CFEqual(focused, bound.window) else { break }
            }
            if let before, let after = BrowserTabs.read(bound), before.confirms(after, opening: opening),
               keyboardWindow(bound), gate.isRunning, !gate.recentInput, gate.inputStamp == stamp {
                result = Outcome(effect: "confirmed", evidence: opening ? "tab_opened" : "tab_closed", focus: previous)
            }
            // Only a new tab's own address field can become the next
            // keyboard destination. Never inherit a field in another page.
            if opening, let focus = keyboardFocus(bound), let address = HandsAX.node(focus),
               Self.browserChrome(address, bundle: bound.bundle), !address.secure {
                result.focus = focus
            }
            if result.evidence != nil || before == nil { break }
            Thread.sleep(forTimeInterval: 0.04)
        } while ProcessInfo.processInfo.systemUptime < end
        if !keyboardWindow(bound), !HandsAX.isGone(bound.window), !closed(bound),
           HandsWindows.sheetElements(of: bound.window).isEmpty {
            var moved = focusFailure(bound, "The shortcut was already sent. Inspect the tab strip before continuing.")
            moved.effect = "sent"
            moved.verification = "focus_moved"
            return moved
        }
        return result
    }
}
