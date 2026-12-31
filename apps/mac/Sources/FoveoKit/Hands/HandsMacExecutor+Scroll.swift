import AppKit
import ApplicationServices

extension HandsMacExecutor {
    static func pagesDocument(_ step: JSONObject) -> Bool {
        step.string("do") == "scroll" && step["target"] == nil && ["", "page_down", "page_up"].contains(step.string("by"))
    }

    /// The first AXScrollArea in a browser may belong to its sidebar. Send
    /// one wheel event inside the page and observe the same content moving.
    func scrollPage(down: Bool, bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        gate.backgroundWork(in: nil)
        if gate.recentInput, gate.pauseByYou(.pointer) { return Outcome(status: "not_run", interrupted: true) }
        let pauses = gate.observe().pauses
        let changed = Outcome(status: "failed", stop: "target_changed", detail: "The page or its viewport changed. Look again.")
        guard canPost, keyboardWindow(bound), let page = Self.webArea(bound.window), owns(page, in: bound),
              let frame = HandsAX.node(page)?.frame, let window = windowFrame(bound) else {
            return focusFailure(bound, "The browser page must be visible in the active window to scroll it.")
        }
        let viewport = window.intersection(frame)
        guard viewport.height > 8, viewport.width > 8 else { return changed }
        // A wheel over a nested list can move its rows while the document stays
        // still. Avoid those bounds, and track the container itself, never its rows.
        func nested(_ item: HandsNode) -> Bool {
            ["AXScrollArea", "AXScrollBar", "AXWebArea", "AXList", "AXTable", "AXOutline", "AXGrid"].contains(item.axRole)
        }
        var excluded = [CGRect]()
        var content = [HandsNode]()
        HandsAX.walk(page, budget: 0.15, maxNodes: 300) { item, depth, _ in
            guard depth > 0 else { return true }
            let container = nested(item)
            if let rect = item.frame, rect.height > 1, rect.width > 1, viewport.intersects(rect) {
                if container { excluded.append(rect.insetBy(dx: -2, dy: -2)) }
                if content.count < 12, !item.secure,
                   container || ["text", "heading", "button", "link", "img", "textbox"].contains(item.role) {
                    content.append(item)
                }
            }
            return !container
        }
        let points = [(0.5, 0.5), (0.5, 0.125), (0.5, 0.875), (0.125, 0.5), (0.875, 0.5)].map { x, y in
            CGPoint(x: viewport.minX + viewport.width * x, y: viewport.minY + viewport.height * y)
        }
        let blocked = Outcome(status: "failed", stop: "occluded",
                              detail: "There is no clear page scroll point outside other controls. Try scrolling to a named item.")
        guard let point = points.first(where: { point in
            Self.onDisplay(point) && !excluded.contains(where: { $0.contains(point) })
        }) else { return blocked }
        clearPath(HandsPillPlacement.keepOut(target: CGRect(origin: point, size: .zero), path: [point], window: window))
        func samePage() -> Bool {
            keyboardWindow(bound) && windowFrame(bound) == window && owns(page, in: bound)
                && HandsAX.node(page)?.frame == frame
        }
        func surface() -> AXUIElement? {
            guard !gate.pillContains(point), menusNow(bound).isEmpty,
                  let hit = HandsAX.hit(at: point), owns(hit, in: bound) else { return nil }
            var current = hit
            for _ in 0..<64 {
                if CFEqual(current, page) { return hit }
                guard let item = HandsAX.node(current), !item.secure, !nested(item),
                      !["spinbutton", "slider", "combobox", "textbox", "searchbox"].contains(item.role),
                      let parent = HandsAX.parent(current) else { return nil }
                current = parent
            }
            return nil
        }
        // Chromium answers a hit test from its cache while asking the renderer
        // asynchronously. After a scroll, wait for two matching reads on this
        // same page before sampling content. No input is sent while waiting.
        guard var hit = surface() else { return blocked }
        let until = ProcessInfo.processInfo.systemUptime + 0.25
        while true {
            settle.wait(quiet: 0.035, cap: 0.06)
            guard gate.isRunning, !gate.recentInput, gate.observe().pauses == pauses else {
                return Outcome(status: "not_run", interrupted: true)
            }
            guard samePage() else { return changed }
            guard let next = surface() else { return blocked }
            if CFEqual(hit, next) { break }
            guard ProcessInfo.processInfo.systemUptime < until else {
                return Outcome(status: "failed", stop: "target_changed", detail: "The content under the scroll point did not settle.")
            }
            hit = next
        }
        func position(_ node: HandsNode) -> CGFloat? {
            guard let fresh = HandsAX.node(node.element), fresh.fingerprint == node.fingerprint,
                  HandsAX.isInside(node.element, page) else { return nil }
            return fresh.frame?.midY
        }
        let anchors = content.compactMap { item in position(item).map { (item, $0) } }
        guard !anchors.isEmpty else {
            return Outcome(status: "failed", stop: "not_visible", detail: "There is no readable page content to track. Try scrolling to a named item.")
        }
        let pixels = Int32(min(viewport.height * 0.85, 10000))
        guard let event = synthetic.scroll(at: point, pixels: down ? -pixels : pixels),
              samePage(), !gate.pillContains(point) else { return changed }
        // Mouse and wheel events need window-server hit testing. A PID alone
        // doesn't route a wheel event to the view under the point in Chrome.
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        guard HandsWindows.cover(at: point, in: rows, me: getpid(), window: bound.id, pid: bound.pid,
                                 companions: [], security: Self.protectedWindow) == .clear else { return blocked }
        guard let current = surface(), CFEqual(current, hit), keyboardWindow(bound) else {
            return Outcome(status: "failed", stop: "target_changed", detail: "The scroll point changed before dispatch. Nothing was sent.")
        }
        guard gate.isRunning, !gate.recentInput, gate.observe().pauses == pauses else {
            return Outcome(status: "not_run", interrupted: true)
        }
        post(event)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.85
        var previous: [CGFloat?]?
        repeat {
            settle.wait(quiet: max(quiet, 0.06), cap: 0.2)
            guard gate.isRunning, gate.observe().pauses == pauses else { return Outcome(status: "unknown", interrupted: true) }
            guard samePage() else { return changed }
            let positions = anchors.map { position($0.0) }
            if previous == positions, zip(anchors, positions).contains(where: { anchor, position in
                guard let position else { return false }
                return down ? position < anchor.1 - 1 : position > anchor.1 + 1
            }) { return Outcome.read("scroll_changed") }
            previous = positions
        } while ProcessInfo.processInfo.systemUptime < deadline
        return Outcome(status: "failed", effect: "unverified", stop: "step_failed",
                       detail: "Could not verify page movement. Check whether the page is at its edge before continuing.")
    }

    /// A named scroll promises a usable row. Scroll only the target or its
    /// enclosing row, and check the same element inside every clipping viewport.
    func reveal(_ target: HandsNode, in bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        var didScroll = false
        return reveal(target, in: bound, settle: settle, quiet: quiet, scrolled: &didScroll)
    }

    func reveal(_ target: HandsNode, in bound: Bound, settle: HandsSettle, quiet: TimeInterval, scrolled: inout Bool) -> Outcome {
        struct Position {
            var visible = false
            var web = false
            var rect: CGRect?
            var action: AXUIElement?
            var bar: AXUIElement?
            var direction = 0
        }
        func inspect(afterReveal: Bool = false) -> Position? {
            guard owns(target.element, in: bound), let item = HandsAX.node(target.element),
                  item.fingerprint == target.fingerprint, var viewport = windowFrame(bound) else { return nil }
            var current = item
            var position = Position()
            var hidden = false
            for _ in 0..<64 {
                if CFEqual(current.element, bound.window) {
                    if let rect = item.frame, !rect.isEmpty, !hidden {
                        position.rect = rect
                        position.visible = viewport.contains(CGPoint(x: rect.midX, y: rect.midY))
                        if position.web {
                            // Chromium clips offscreen bounds to the viewport, even
                            // reporting a one-point strip for an unseen heading.
                            // Ask the renderer to reveal edge items before trusting them.
                            let edge = !viewport.insetBy(dx: 2, dy: 2).contains(rect)
                            position.visible = position.visible && rect.height > 1 && rect.width > 1
                                && (!edge || afterReveal && rect.height >= 8 && rect.width >= 8)
                        }
                    }
                    return position
                }
                if HandsAX.attribute(current.element, "AXHidden") as? Bool == true { hidden = true }
                if current.axRole == "AXWebArea" { position.web = true }
                if current.axRole == "AXScrollArea" || current.axRole == "AXWebArea" {
                    guard let frame = current.frame, !frame.isEmpty else { return nil }
                    viewport = viewport.intersection(frame)
                    if position.direction == 0, let rect = item.frame, !rect.isEmpty,
                       rect.midY < frame.minY || rect.midY >= frame.maxY {
                        position.direction = rect.midY < frame.minY ? -1 : 1
                        position.bar = HandsAX.related(current.element, kAXVerticalScrollBarAttribute)
                    }
                }
                if position.action == nil, (CFEqual(current.element, target.element) || ["AXRow", "AXCell"].contains(current.axRole)),
                   actions(current.element).contains("AXScrollToVisible") { position.action = current.element }
                guard let parent = HandsAX.parent(current.element), let node = HandsAX.node(parent) else { return nil }
                current = node
            }
            return nil
        }
        let failure = Outcome(status: "failed", stop: "not_visible")
        guard var position = inspect() else { return failure }
        if position.visible { return Outcome.read("target_visible") }
        let pauses = gate.observe().pauses
        let deadline = Date().addingTimeInterval(1.2)
        if let action = position.action, owns(action, in: bound), gate.isRunning {
            let sent = axDone(AXUIElementPerformAction(action, "AXScrollToVisible" as CFString))
            if sent { scrolled = true }
            // A smooth reveal can continue after the first quiet interval.
            let until = Date().addingTimeInterval(0.75)
            repeat {
                settle.wait(quiet: max(quiet, 0.06))
                guard gate.isRunning, gate.observe().pauses == pauses else { return Outcome(status: "unknown", interrupted: true) }
                guard let next = inspect(afterReveal: sent), next.web == position.web else { return failure }
                if next.visible, !next.web || (position.visible && next.rect == position.rect) { return Outcome.read("target_visible") }
                position = next
            } while sent && Date() < until
        }

        if position.web { return failure }

        // Not every list implements AXScrollToVisible. Narrow the range of its
        // own scrollbar using the item's live position. Never scroll a sibling.
        guard let bar = position.bar, owns(bar, in: bound), settable(bar, kAXValueAttribute) else { return failure }
        var low = (HandsAX.attribute(bar, kAXMinValueAttribute) as? NSNumber)?.doubleValue ?? 0
        var high = (HandsAX.attribute(bar, kAXMaxValueAttribute) as? NSNumber)?.doubleValue ?? 1
        for _ in 0..<10 {
            guard Date() < deadline, let current = (HandsAX.attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue,
                  current >= low, current <= high, low < high, let owner = position.bar, CFEqual(owner, bar),
                  owns(bar, in: bound), owns(target.element, in: bound), gate.isRunning else { return failure }
            if position.direction < 0 { high = current } else { low = current }
            let next = (low + high) / 2
            guard next.isFinite, next != current, gate.isRunning,
                  AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next)) == .success else { return failure }
            scrolled = true
            settle.wait(quiet: max(quiet, 0.04))
            guard gate.isRunning else { return Outcome(status: "unknown", interrupted: true) }
            guard let updated = inspect() else { return failure }
            if updated.visible { return Outcome.read("target_visible") }
            position = updated
        }
        return failure
    }

    /// Walks up from a list/outline/table to its enclosing AXScrollArea, stopping at the window/sheet boundary.
    static func enclosingScrollArea(of element: AXUIElement) -> AXUIElement? {
        var current: AXUIElement? = HandsAX.parent(element)
        for _ in 0..<12 {
            guard let here = current, let role = HandsAX.string(here, kAXRoleAttribute) else { return nil }
            if role == "AXScrollArea" { return here }
            if ["AXWindow", "AXSheet", "AXApplication"].contains(role) { return nil }
            current = HandsAX.parent(here)
        }
        return nil
    }

    /// Wheel delta and pulse count for smooth native scroll fallback when an AXScrollArea
    /// has no settable vertical scrollbar (e.g. macOS overlay scrollbars in NSOpenPanel list view).
    static func scrollWheelDelta(by: String, viewportHeight: CGFloat) -> (pixels: Int32, pulses: Int) {
        let page = Int32(max(80, min(viewportHeight * 0.75, 800)))
        switch by {
        case "top": return (page, 4)
        case "bottom": return (-page, 4)
        case "page_up": return (page, 1)
        default: return (-page, 1)
        }
    }

    private func findScrollArea(for element: AXUIElement) -> AXUIElement? {
        let role = HandsAX.string(element, kAXRoleAttribute) ?? ""
        if role == "AXScrollArea" { return element }
        if ["AXOutline", "AXTable", "AXList", "AXBrowser", "AXRow", "AXCell", "AXTextArea"].contains(role),
           let enclosing = Self.enclosingScrollArea(of: element) {
            return enclosing
        }
        var area: AXUIElement?
        HandsAX.walk(element, budget: 0.2) { node, _, _ in
            if node.axRole == "AXScrollArea" { area = node.element }
            return area == nil
        }
        return area ?? Self.enclosingScrollArea(of: element)
    }

    func scroll(_ by: String, in element: AXUIElement, bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        let area = findScrollArea(for: element)
        if let area, let bar = HandsAX.related(area, kAXVerticalScrollBarAttribute), settable(bar, kAXValueAttribute) {
            let current = (HandsAX.attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue ?? 0
            let next: Double
            switch by {
            case "top": next = 0
            case "bottom": next = 1
            case "page_up": next = max(0, current - 0.25)
            default: next = min(1, current + 0.25)
            }
            AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
            settle.wait(quiet: quiet)
            let now = (HandsAX.attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue
            return Outcome.read(now != nil && now != current ? "value_changed" : nil, otherwise: "unverified")
        }
        return scrollWheel(by, in: area ?? element, bound: bound, settle: settle, quiet: quiet)
    }

    private func scrollWheel(_ by: String, in container: AXUIElement, bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        let unavailable = Outcome(status: "failed", stop: "step_failed", detail: "Nothing here scrolls through Accessibility.")
        guard canPost, let containerFrame = HandsAX.node(container)?.frame, !containerFrame.isEmpty,
              let window = windowFrame(bound) else { return unavailable }
        let viewport = window.intersection(containerFrame)
        guard viewport.width > 8, viewport.height > 8 else { return unavailable }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != bound.pid {
            activateWindow(pid: bound.pid, window: bound.id, element: bound.window, allowed: { [gate] in gate.isRunning })
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
        }
        let points = [(0.5, 0.5), (0.5, 0.25), (0.5, 0.75), (0.25, 0.5)].map { x, y in
            CGPoint(x: viewport.minX + viewport.width * x, y: viewport.minY + viewport.height * y)
        }
        guard let point = points.first(where: Self.onDisplay) else { return unavailable }
        clearPath(HandsPillPlacement.keepOut(target: CGRect(origin: point, size: .zero), path: [point], window: window))
        guard !gate.pillContains(point) else {
            return Outcome(status: "failed", stop: "occluded", detail: "Foveo's pill covers the scroll area.")
        }
        func surfaceClear() -> Bool {
            guard windowFrame(bound) == window, !gate.pillContains(point) else { return false }
            let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            let panelHelpers = HandsWindows.panelServiceCompanions(of: window, rows: rows)
            return HandsWindows.cover(at: point, in: rows, me: getpid(), window: bound.id, pid: bound.pid,
                                      companions: companions(bound), panelHelpers: panelHelpers, security: Self.protectedWindow) == .clear
        }
        guard surfaceClear() else {
            return Outcome(status: "failed", stop: "occluded", detail: "Another window covers the scroll area.")
        }
        var anchors = [(element: AXUIElement, midY: CGFloat)]()
        HandsAX.walk(container, budget: 0.15, maxNodes: 250) { node, depth, _ in
            guard depth > 0 else { return true }
            if ["row", "cell", "text", "button"].contains(node.role), let rect = node.frame, viewport.intersects(rect) {
                anchors.append((node.element, rect.midY))
            }
            return anchors.count < 8
        }
        let bar = HandsAX.related(container, kAXVerticalScrollBarAttribute)
        let barBefore = bar.flatMap { (HandsAX.attribute($0, kAXValueAttribute) as? NSNumber)?.doubleValue }
        let (pixels, pulses) = Self.scrollWheelDelta(by: by, viewportHeight: viewport.height)
        for index in 0..<pulses {
            guard gate.isRunning, !gate.recentInput else {
                return Outcome(status: index == 0 ? "not_run" : "unknown", interrupted: true)
            }
            guard surfaceClear(), HandsAX.node(container)?.frame == containerFrame else {
                return Outcome(status: "failed", effect: index == 0 ? nil : "sent", stop: "target_changed",
                               detail: "The scroll surface changed before dispatch.")
            }
            guard let event = synthetic.scroll(at: point, pixels: pixels) else { return unavailable }
            post(event)
            if index + 1 < pulses { Thread.sleep(forTimeInterval: 0.04) }
        }
        settle.wait(quiet: max(quiet, 0.06))
        guard windowFrame(bound) == window, HandsAX.node(container)?.frame == containerFrame else {
            return Outcome(effect: "sent")
        }
        let scrollingDown = pixels < 0
        if by == "top" || by == "bottom" {
            if let bar, let barAfter = (HandsAX.attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue {
                let reachedEdge = by == "top" ? barAfter <= 0.001 : barAfter >= 0.999
                if reachedEdge && barBefore != barAfter { return Outcome.read("scroll_changed") }
            }
            return Outcome(effect: "sent")
        }
        if let bar, let barBefore, let barAfter = (HandsAX.attribute(bar, kAXValueAttribute) as? NSNumber)?.doubleValue,
           scrollingDown ? barAfter > barBefore : barAfter < barBefore {
            return Outcome.read("scroll_changed")
        }
        let moved = anchors.contains { anchor in
            guard let rect = HandsAX.node(anchor.element)?.frame else { return false }
            return scrollingDown ? rect.midY < anchor.midY - 1 : rect.midY > anchor.midY + 1
        }
        return Outcome.read(moved ? "scroll_changed" : nil)
    }

    /// Pure predicate for sticky-header occlusion after a web reveal: returns true when the target's
    /// vertical center sits in the top 15% of the viewport and the hit-test element at that point
    /// lies inside a `<header>` / `AXBanner` / `AXNavigation` landmark.
    static func isStickyHeaderOccluded(
        targetFrame: CGRect,
        viewport: CGRect,
        hitAncestors: [(axRole: String, subrole: String, ariaRole: String)]
    ) -> Bool {
        guard viewport.height > 20, !targetFrame.isEmpty else { return false }
        guard targetFrame.midY <= viewport.minY + viewport.height * 0.15 else { return false }
        let headerSubroles: Set<String> = ["AXLandmarkBanner", "AXLandmarkNavigation", "AXApplicationNavigation"]
        let headerAriaRoles: Set<String> = ["banner", "navigation", "header"]
        return hitAncestors.contains { ancestor in
            ancestor.axRole == "AXHeader"
                || ancestor.axRole == "AXBanner"
                || ancestor.axRole == "AXNavigation"
                || headerSubroles.contains(ancestor.subrole)
                || headerAriaRoles.contains(ancestor.ariaRole.lowercased())
        }
    }

    /// Pure state machine for post-scroll web hit-test settling and optional single sticky-header nudge.
    /// Polls until `hitOK()` succeeds, aborting immediately when `allowed()` becomes false. If the
    /// initial settle window ends while `stickyOccluded()` holds (and `allowStickyNudge` is true),
    /// runs `emitUpwardNudge()` once and re-verifies `hitOK()`.
    static func runSettlePageHit(
        maxPolls: Int,
        allowStickyNudge: Bool,
        allowed: () -> Bool,
        hitOK: () -> Bool,
        stickyOccluded: () -> Bool,
        emitUpwardNudge: () -> Bool,
        sleepPoll: () -> Void,
        sleepAfterNudge: () -> Void
    ) -> (matched: Bool, polls: Int, nudged: Bool) {
        var polls = 0
        for attempt in 0..<max(1, maxPolls) {
            guard allowed() else { return (false, polls, false) }
            polls += 1
            if hitOK() { return (true, polls, false) }
            if attempt + 1 < maxPolls {
                sleepPoll()
            }
        }
        guard allowed(), allowStickyNudge, stickyOccluded() else {
            return (false, polls, false)
        }
        guard emitUpwardNudge() else { return (false, polls, false) }
        sleepAfterNudge()
        guard allowed() else { return (false, polls, true) }
        // Allow Chromium's hit-test cache to refresh after the single upward nudge.
        for attempt in 0..<4 {
            guard allowed() else { return (false, polls, true) }
            polls += 1
            if hitOK() { return (true, polls, true) }
            if attempt < 3 { sleepPoll() }
        }
        return (false, polls, true)
    }

    /// Waits for Chromium/WebKit's hit-test cache to settle after a web reveal (polling every 30ms
    /// up to `timeout`, default 300ms, aborting immediately on takeover/pause). If the target is
    /// tucked under a sticky header in the top 15% of the viewport, emits one small upward wheel
    /// nudge (`+120px`), settles 120ms, re-reads `fresh.frame`, and re-verifies `pageHit` once.
    func settlePageHit(
        _ node: HandsNode,
        bound: Bound,
        settle: HandsSettle,
        pauses: Int64,
        timeout: TimeInterval = 0.30,
        allowStickyNudge: Bool = true
    ) -> HandsNode? {
        func stillAllowed() -> Bool {
            gate.isRunning && !gate.recentInput && gate.observe().pauses == pauses
        }
        var settledNode: HandsNode?
        var latestFresh: HandsNode?

        func checkHit() -> Bool {
            guard stillAllowed(),
                  let fresh = HandsAX.node(node.element),
                  fresh.fingerprint == node.fingerprint,
                  !fresh.secure, !fresh.refuses else { return false }
            latestFresh = fresh
            if pageHit(fresh, bound: bound, system: false) {
                settledNode = fresh
                return true
            }
            return false
        }

        func stillAliveAndAllowed() -> Bool {
            stillAllowed() && !HandsAX.isDetachedOrGone(node.element)
        }

        func webViewport(for element: AXUIElement) -> CGRect? {
            guard let window = windowFrame(bound) else { return nil }
            if let page = Self.webArea(of: element) ?? Self.webArea(bound.window),
               let pageFrame = HandsAX.node(page)?.frame, !pageFrame.isEmpty {
                let intersected = window.intersection(pageFrame)
                if !intersected.isNull, intersected.width > 8, intersected.height > 8 {
                    return intersected
                }
            }
            return window
        }

        func stickyHeaderDetected() -> Bool {
            guard let fresh = latestFresh ?? HandsAX.node(node.element),
                  let rect = fresh.frame, !rect.isEmpty,
                  let viewport = webViewport(for: fresh.element),
                  let hit = HandsAX.hit(at: CGPoint(x: rect.midX, y: rect.midY), in: bound.pid) else {
                return false
            }
            var ancestors = [(axRole: String, subrole: String, ariaRole: String)]()
            var cursor: AXUIElement? = hit
            for _ in 0..<24 {
                guard let current = cursor else { break }
                if CFEqual(current, bound.window) { break }
                let axRole = HandsAX.string(current, kAXRoleAttribute) ?? ""
                let subrole = HandsAX.string(current, kAXSubroleAttribute) ?? ""
                let ariaRole = HandsAX.string(current, "AXARIARole") ?? ""
                ancestors.append((axRole, subrole, ariaRole))
                if axRole == "AXWebArea" { break }
                cursor = HandsAX.parent(current)
            }
            return Self.isStickyHeaderOccluded(targetFrame: rect, viewport: viewport, hitAncestors: ancestors)
        }

        func sendUpwardNudge() -> Bool {
            guard canPost, stillAllowed(), keyboardWindow(bound),
                  let fresh = latestFresh ?? HandsAX.node(node.element),
                  let viewport = webViewport(for: fresh.element) else { return false }
            let point = CGPoint(x: viewport.midX, y: viewport.minY + viewport.height * 0.65)
            guard Self.onDisplay(point), !gate.pillContains(point),
                  let window = windowFrame(bound) else { return false }
            let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            let panelHelpers = HandsWindows.panelServiceCompanions(of: window, rows: rows)
            let owned = companions(bound).union(HandsWindows.ownedCompanions(of: bound, rows: rows))
            guard HandsWindows.cover(at: point, in: rows, me: getpid(), window: bound.id, pid: bound.pid,
                                     companions: owned, panelHelpers: panelHelpers, security: Self.protectedWindow) == .clear else {
                return false
            }
            guard let event = synthetic.scroll(at: point, pixels: 120) else { return false }
            post(event)
            return true
        }

        let interval: TimeInterval = 0.03
        let maxPolls = max(1, Int((timeout / interval).rounded(.up)) + 1)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let result = Self.runSettlePageHit(
            maxPolls: maxPolls,
            allowStickyNudge: allowStickyNudge,
            allowed: stillAliveAndAllowed,
            hitOK: checkHit,
            stickyOccluded: stickyHeaderDetected,
            emitUpwardNudge: sendUpwardNudge,
            sleepPoll: {
                guard ProcessInfo.processInfo.systemUptime < deadline, stillAllowed() else { return }
                settle.wait(quiet: interval, cap: interval)
            },
            sleepAfterNudge: {
                let nudgeEnd = ProcessInfo.processInfo.systemUptime + 0.12
                while ProcessInfo.processInfo.systemUptime < nudgeEnd, stillAllowed() {
                    settle.wait(quiet: 0.03, cap: 0.04)
                }
            }
        )
        return result.matched ? settledNode : nil
    }
}
