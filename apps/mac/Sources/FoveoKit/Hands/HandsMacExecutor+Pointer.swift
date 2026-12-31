import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// The slider's draggable thumb frame (AXValueIndicator) when exposed inside the slider bounds.
    static func sliderThumbFrame(of element: AXUIElement, in sliderFrame: CGRect) -> CGRect? {
        for child in HandsAX.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            guard HandsAX.string(child, kAXRoleAttribute) == "AXValueIndicator",
                  let origin = HandsAX.point(HandsAX.attribute(child, kAXPositionAttribute)),
                  let size = HandsAX.size(HandsAX.attribute(child, kAXSizeAttribute)),
                  size.width > 0, size.height > 0 else { continue }
            let rect = CGRect(origin: origin, size: size)
            if sliderFrame.insetBy(dx: -4, dy: -4).contains(rect) { return rect }
        }
        return nil
    }

    /// Map a target point inside a slider's outer frame into its active thumb-center travel range
    /// `[min + radius, max - radius]`, preventing the typical 5-10% overshoot near slider ends.
    static func sliderInsetPoint(_ point: CGPoint, sliderFrame: CGRect, thumbSize: CGSize?) -> CGPoint {
        let horizontal = sliderFrame.width >= sliderFrame.height
        if horizontal {
            let thumbWidth = thumbSize?.width ?? min(sliderFrame.height, sliderFrame.width * 0.25)
            let radius = min(thumbWidth / 2, sliderFrame.width / 2)
            let span = sliderFrame.width - 2 * radius
            guard span > 1, sliderFrame.width > 1 else { return point }
            let fraction = min(1, max(0, (point.x - sliderFrame.minX) / sliderFrame.width))
            return CGPoint(x: sliderFrame.minX + radius + fraction * span, y: point.y)
        } else {
            let thumbHeight = thumbSize?.height ?? min(sliderFrame.width, sliderFrame.height * 0.25)
            let radius = min(thumbHeight / 2, sliderFrame.height / 2)
            let span = sliderFrame.height - 2 * radius
            guard span > 1, sliderFrame.height > 1 else { return point }
            let fraction = min(1, max(0, (point.y - sliderFrame.minY) / sliderFrame.height))
            return CGPoint(x: point.x, y: sliderFrame.minY + radius + fraction * span)
        }
    }

    /// Pure Y-mirror coordinate calculation inside a container's bounds (Quartz top-left coordinates),
    /// used to correct bottom-left AppKit/SceneKit views (such as Apple Chess 3D) that report unflipped `AXPosition` Y.
    static func mirrorY(_ point: CGPoint, in container: CGRect) -> CGPoint {
        CGPoint(x: point.x, y: container.minY + (container.maxY - point.y))
    }

    enum VerifiedPoint: Equatable {
        case matched(CGPoint, mirrored: Bool)
        case mismatch(foundDescription: String)
    }

    /// Pure pre-click hit verification: verifies `point` hits the intended element, and on a mismatch
    /// probes the Y-mirrored point inside `containerFrame`. Succeeds ONLY when `hitAt` confirms the
    /// exact intended target; fails closed otherwise.
    static func verifyOrMirrorPoint(
        _ point: CGPoint,
        containerFrame: CGRect,
        matchesAt: (CGPoint) -> (matches: Bool, description: String)
    ) -> VerifiedPoint {
        let direct = matchesAt(point)
        if direct.matches { return .matched(point, mirrored: false) }
        guard containerFrame.height > 2 else { return .mismatch(foundDescription: direct.description) }
        let mirrored = mirrorY(point, in: containerFrame)
        if abs(mirrored.y - point.y) > 1, containerFrame.contains(mirrored) {
            let probed = matchesAt(mirrored)
            if probed.matches { return .matched(mirrored, mirrored: true) }
        }
        return .mismatch(foundDescription: direct.description)
    }

    /// Pure post-switch Z-order settle loop: returns immediately with zero sleep when already frontmost
    /// and uncovered, aborts immediately on `.security` or cancellation, and otherwise polls up to `timeout`.
    static func settleZOrder(
        timeout: TimeInterval,
        pollInterval: TimeInterval = 0.025,
        running: () -> Bool,
        isFrontmost: () -> Bool,
        checkCover: () -> HandsWindows.Cover,
        sleep: (TimeInterval) -> Void
    ) -> HandsWindows.Cover {
        var state = checkCover()
        if state == .security || (isFrontmost() && state == .clear) { return state }
        let deadline = Date().addingTimeInterval(timeout)
        while running(), Date() < deadline {
            sleep(pollInterval)
            guard running() else { break }
            state = checkCover()
            if state == .security || (isFrontmost() && state == .clear) { return state }
        }
        return state
    }

    /// Finds the nearest enclosing coordinate container (`AXGroup`, `AXLayoutArea`, `AXScrollArea`)
    /// larger than `targetNode.frame` and containing `point`, falling back to `windowFrame` content area.
    private static func enclosingContainerFrame(for targetNode: HandsNode, point: CGPoint, windowFrame: CGRect) -> CGRect {
        let targetArea = (targetNode.frame?.width ?? 0) * (targetNode.frame?.height ?? 0)
        var current = HandsAX.parent(targetNode.element)
        for _ in 0..<8 {
            guard let el = current, let parentNode = HandsAX.node(el) else { break }
            if ["AXWindow", "AXApplication"].contains(parentNode.axRole) { break }
            if ["AXGroup", "AXLayoutArea", "AXScrollArea"].contains(parentNode.axRole),
               let rect = parentNode.frame,
               rect.width * rect.height > targetArea + 1,
               rect.contains(point) {
                return rect
            }
            current = HandsAX.parent(el)
        }
        let titlebar: CGFloat = windowFrame.height > 60 ? 28 : 0
        return CGRect(x: windowFrame.minX, y: windowFrame.minY + titlebar,
                      width: windowFrame.width, height: max(1, windowFrame.height - titlebar))
    }

    enum PointVerification {
        case verified(CGPoint)
        case refused(Outcome)
    }

    /// Live pre-click/pre-drag hit verification for a semantic target: confirms `point` actually hits
    /// `targetNode` via in-app `AXUIElementCopyElementAtPosition`; if it hits a mismatched sibling
    /// (e.g. Apple Chess's upside-down 3D board `AXPosition`), probes the Y-mirrored point inside the
    /// container and fails closed with `target_changed` if neither hits the intended element.
    func verifyAndCorrectPoint(for targetNode: HandsNode, point: CGPoint, bound: Bound, windowFrame: CGRect) -> PointVerification {
        Self.onOwner(bound.pid) {
            let container = Self.enclosingContainerFrame(for: targetNode, point: point, windowFrame: windowFrame)
            func probe(_ pt: CGPoint) -> (exactMatch: Bool, containerOnly: Bool, description: String) {
                guard let hitElement = HandsAX.hit(at: pt, in: bound.pid) else {
                    return (false, false, "nothing")
                }
                if CFEqual(hitElement, targetNode.element) || HandsAX.isInside(hitElement, targetNode.element, limit: 8) {
                    return (true, false, Self.describe(targetNode))
                }
                // Walk up from hitElement (e.g. static text inside a button) to see if it belongs to targetNode.
                var cur: AXUIElement? = hitElement
                var topHitNode: HandsNode?
                for _ in 0..<6 {
                    guard let el = cur, let read = HandsAX.node(el) else { break }
                    if topHitNode == nil && HandsAX.interactive.contains(read.role) { topHitNode = read }
                    if CFEqual(el, targetNode.element) || (!targetNode.fingerprint.isEmpty && read.fingerprint == targetNode.fingerprint) {
                        return (true, false, Self.describe(targetNode))
                    }
                    if ["AXWindow", "AXApplication"].contains(read.axRole) { break }
                    cur = HandsAX.parent(el)
                }
                let hitNode = topHitNode ?? HandsAX.node(hitElement)
                if let hitNode, !HandsAX.interactive.contains(hitNode.role),
                   HandsAX.isInside(targetNode.element, hitNode.element, limit: 6) {
                    return (false, true, Self.describe(hitNode))
                }
                let desc = hitNode.map(Self.describe) ?? "another element"
                return (false, false, desc)
            }

            let direct = probe(point)
            if direct.exactMatch { return .verified(point) }
            let mirrored = Self.mirrorY(point, in: container)
            if abs(mirrored.y - point.y) > 1, container.contains(mirrored) {
                let mirrorProbe = probe(mirrored)
                if mirrorProbe.exactMatch { return .verified(mirrored) }
            }
            // If the view's accessibilityHitTest only returns the enclosing non-interactive container
            // (and mirror did not hit the target directly), accept the reported point rather than falsely failing.
            if direct.containerOnly { return .verified(point) }
            let targetLabel = HandsAX.clean(targetNode.name.isEmpty ? Self.describe(targetNode) : targetNode.name, 60)
            return .refused(Outcome(
                status: "failed",
                stop: "target_changed",
                detail: "Target \"\(targetLabel)\" is not at its reported frame (found \(direct.description) there). Use image coordinates from a fresh look."
            ))
        }
    }

    /// A control as the pill and the agent read it: its role and name.
    static func describe(_ node: HandsNode) -> String {
        let role = node.role.isEmpty ? "the control" : "the \(node.role)"
        return node.name.isEmpty ? role : "\(role) \"\(HandsAX.clean(node.name, 40))\""
    }

    static func protectedWindow(_ pid: pid_t) -> Bool {
        let bundle = HandsWindows.bundleID(pid)
        return HandsGuard.systemSecurity.contains(bundle) || HandsGuard.passwordManagers.contains(bundle)
    }

    /// A renderer can move or cover an item between a reveal and a press.
    /// Only accept its own hit or non-interactive content inside that control.
    func pageHit(_ node: HandsNode, bound: Bound, system: Bool) -> Bool {
        guard let rect = node.frame, owns(node.element, in: bound), HandsWindows.sheetElements(of: bound.window).isEmpty,
              let fresh = HandsAX.node(node.element), fresh.frame == rect, fresh.fingerprint == node.fingerprint,
              !fresh.refuses, !fresh.secure, menusNow(bound).isEmpty,
              let hit = HandsAX.hit(at: CGPoint(x: rect.midX, y: rect.midY), in: system ? nil : bound.pid) else { return false }
        var current = hit
        for _ in 0..<16 {
            if CFEqual(current, node.element) { return true }
            guard let child = HandsAX.node(current), !child.secure, !HandsAX.interactive.contains(child.role),
                  let parent = HandsAX.parent(current) else { return false }
            current = parent
        }
        return false
    }

    /// Strict frame match for buttons and web controls; tolerates minor hover/padding jitter on
    /// native NSBrowser/NSOutlineView rows and cells as long as the click point stays inside the row.
    static func clickFrameMatches(original: CGRect, current: CGRect, point: CGPoint, flexibleRow: Bool) -> Bool {
        if !flexibleRow { return current == original }
        return current.contains(point) && abs(current.midY - original.midY) <= 4 && abs(current.height - original.height) <= 6
    }

    /// Re-verify a recycled native list/browser row right under `point` with the exact same identity,
    /// parent container, and unique fingerprint so another same-name row can never substitute.
    private func reboundRow(at point: CGPoint, matching node: HandsNode, originalParent: AXUIElement?,
                            in bound: Bound, originalFrame: CGRect) -> HandsNode? {
        guard !node.name.isEmpty, let hit = HandsAX.hit(at: point, in: bound.pid) else { return nil }
        var current: AXUIElement? = hit
        for _ in 0..<8 {
            guard let here = current else { return nil }
            if let candidate = HandsAX.node(here),
               candidate.fingerprint == node.fingerprint,
               !candidate.secure, !candidate.refuses,
               let rect = candidate.frame,
               Self.clickFrameMatches(original: originalFrame, current: rect, point: point, flexibleRow: true) {
                guard let originalParent, let candidateParent = HandsAX.parent(candidate.element),
                      CFEqual(originalParent, candidateParent) else { return nil }
                let siblings = (HandsAX.attribute(candidateParent, kAXVisibleChildrenAttribute) as? [AXUIElement])
                    ?? (HandsAX.attribute(candidateParent, kAXChildrenAttribute) as? [AXUIElement]) ?? []
                let matches = siblings.prefix(200).compactMap(HandsAX.node).filter { $0.fingerprint == node.fingerprint }
                guard matches.count == 1 else { return nil }
                return candidate
            }
            current = HandsAX.parent(here)
        }
        return nil
    }

    /// A control that ignores AXPress: a real click, announced, from the pointer the person can see.
    /// Move, check the gate, down, up (the release always follows a press already sent).
    func click(_ node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval, webPauses: Int64?,
                       checkApproval: () -> Outcome? = { nil }, approvedButton: ApprovedButton? = nil) -> Outcome {
        guard let frame = node.frame, canPost else { return Outcome(status: "failed", stop: "needs_accessibility") }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let flexibleRow = webPauses == nil && approvedButton == nil
            && (["row", "cell"].contains(node.role) || (bound.bundle == "com.apple.finder" && ["img", "group"].contains(node.role)))
        let originalParent = flexibleRow ? HandsAX.parent(node.element) : nil
        var liveNode = node
        var securityBlocker: HandsWindows.Blocker?
        func stillThere(_ node: HandsNode) -> Bool {
            securityBlocker = nil
            if let webPauses {
                guard keyboardWindow(bound), pageHit(node, bound: bound, system: true),
                      gate.observe().pauses == webPauses else { return false }
                if ["checkbox", "switch"].contains(node.role) {
                    guard let current = currentChoice(node, in: bound), current.checked == node.checked else { return false }
                }
            }
            guard !gate.pillContains(point) else { return false }
            if let fresh = HandsAX.node(node.element),
               !fresh.secure, !fresh.refuses,
               (!flexibleRow || fresh.fingerprint == node.fingerprint),
               let currentFrame = fresh.frame,
               Self.clickFrameMatches(original: frame, current: currentFrame, point: point, flexibleRow: flexibleRow) {
                liveNode = fresh
            } else if flexibleRow, let rebuilt = reboundRow(at: point, matching: node, originalParent: originalParent, in: bound, originalFrame: frame) {
                liveNode = rebuilt
            } else {
                return false
            }
            let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
            let panelHelpers = HandsWindows.panelServiceCompanions(of: windowFrame(bound), rows: rows)
            let state = HandsWindows.cover(at: point, in: rows, me: getpid(), window: bound.id, pid: bound.pid,
                                           companions: companions(bound), panelHelpers: panelHelpers, security: Self.protectedWindow)
            if state == .security {
                securityBlocker = HandsWindows.securityBlocker(at: point, in: rows, me: getpid(), window: bound.id, security: Self.protectedWindow)
            }
            return state == .clear
        }
        let front = NSWorkspace.shared.frontmostApplication
        if front?.processIdentifier != bound.pid {
            activateWindow(pid: bound.pid, window: bound.id, element: bound.window, allowed: { [gate] in gate.isRunning })
            report(.acting(HandsActing(intent: "Using the pointer", step: "Clicking \"\(HandsAX.clean(node.name, 40))\" in \(bound.app)",
                                       target: Self.cocoa(frame), note: "Foveo is using the pointer"), agent: nil))
            Thread.sleep(forTimeInterval: 0.25)
        }
        // The bar moves out of the way first; a click that would still land on it is not made.
        clearPath(HandsPillPlacement.keepOut(target: frame, path: [point], window: windowFrame(bound)))
        if gate.pillContains(point) { return Outcome(status: "failed", stop: "occluded", detail: "Foveo's pill covers that control.") }
        guard gate.isRunning, let move = synthetic.move(to: point) else { return Outcome(status: "not_run", interrupted: true) }
        let before = HandsObserved.read(pid: bound.pid, window: bound.window)
        let controlBefore = webPauses == nil ? HandsObserved.ControlState.read(node.element) : nil
        let finderSelectedBefore = webPauses == nil && bound.bundle == "com.apple.finder"
            && FinderItem.read(node.element, in: bound)?.selected(in: bound) == true
        func verifyPosition() -> Outcome? {
            let candidate = approvedButton?.current ?? node
            if stillThere(candidate) { return nil }
            if let blocker = securityBlocker {
                return Outcome(status: "not_run", stop: "system_security",
                               detail: HandsWindows.describeSecurityBlocker(blocker, over: windowFrame(bound) ?? frame))
            }
            guard let approvedButton, HandsAX.isDetachedOrGone(candidate.element) else {
                return Outcome(status: "failed", stop: "target_changed")
            }
            if let failure = checkApproval() { return failure }
            guard stillThere(approvedButton.current) else {
                if let blocker = securityBlocker {
                    return Outcome(status: "not_run", stop: "system_security",
                                   detail: HandsWindows.describeSecurityBlocker(blocker, over: windowFrame(bound) ?? frame))
                }
                return Outcome(status: "failed", stop: "target_changed")
            }
            return nil
        }
        if approvedButton != nil, let failure = checkApproval() { return failure }
        if let failure = verifyPosition() { return failure }
        post(move)
        gate.anchor(point)
        // Let hover handlers publish their replacement before the final
        // approval and hit checks. No down event has been sent yet.
        if approvedButton != nil { settle.wait(quiet: 0.08, cap: 0.2) }
        else { Thread.sleep(forTimeInterval: 0.03) }
        let stamp = gate.inputStamp
        if let failure = checkApproval() { return failure }
        if let failure = verifyPosition() { return failure }
        if let webPauses, gate.observe().pauses != webPauses { return Outcome(status: "failed", stop: "target_changed") }
        guard gate.inputStamp == stamp else { return Outcome(status: "failed", stop: "input_during_approval") }
        guard gate.isRunning, let down = synthetic.mouse(.leftMouseDown, at: point),
              let up = synthetic.mouse(.leftMouseUp, at: point) else { return Outcome(status: "not_run", interrupted: true) }
        menuWatch.notePress(point, pid: bound.pid)
        post(down)
        // A redraw between down and up cancels a browser click. Queue the
        // pair together for approved buttons. Never replay either event.
        if approvedButton == nil { Thread.sleep(forTimeInterval: 0.03) }
        post(up)
        settle.wait(quiet: quiet)
        if webPauses != nil, ["checkbox", "switch"].contains(node.role) {
            return Outcome(effect: "sent", interrupted: !gate.isRunning, verification: "dispatch_only")
        }
        let gone = webPauses == nil && HandsAX.isGone(liveNode.element)
        let after = HandsObserved.read(pid: bound.pid, window: bound.window)
        let finderSelectedAfter = webPauses == nil && bound.bundle == "com.apple.finder" && !gone
            && FinderItem.read(liveNode.element, in: bound)?.selected(in: bound) == true
        let finderSelectionChanged = !finderSelectedBefore && finderSelectedAfter
        let evidence = gone ? "element_gone"
            : (controlBefore?.change(on: liveNode.element)
               ?? (finderSelectionChanged ? "selection_changed" : nil)
               ?? HandsObserved.evidence(before: before, after: after, includeFocus: webPauses == nil || node.role != "button"))
        return Outcome.read(evidence, interrupted: !gate.isRunning)
    }

    static func imagePoints(_ step: JSONObject) -> [(Double, Double)] {
        switch step.string("do") {
        case "click_at": return [step].compactMap(HandsPointer.coordinates)
        case "drag": return [step["from"], step["to"]].compactMap(HandsPointer.coordinates)
        default: return (step["points"] as? [Any] ?? []).compactMap(HandsPointer.coordinates)
        }
    }

    /// What a pointer step would press on, at each point where a button goes down or up.
    struct PointerRead {
        /// A name for a consequential action, "" if unreadable, nil otherwise.
        var submit: String?
        var hits: [HitReport] = []
        /// The window's frame when read, so a re-check after an approval sees a window that moved.
        var frame: CGRect?

        /// Who and what is under each point, and where the window is: equal before and after an approval, or
        /// the step stops with target_changed.
        var signature: [String] { hits.map(\.signature) + [frame.map { "\($0.minX),\($0.minY),\($0.width),\($0.height)" } ?? "-"] }
    }

    /// The picture map a step's points use: the one the running step captured when it was classified (passed in,
    /// even when that was none, so a look that lands mid-step never moves the point); with none passed (a
    /// preview), this window's latest look's.
    private func imageMap(_ bound: Bound, captured: HandsShot.ImageMap??) -> HandsShot.ImageMap? {
        Self.imageMap(captured: captured, latest: stateLock.withLock { observations[bound.id]?.matching(bound)?.picture?.map })
    }

    static func imageMap(captured: HandsShot.ImageMap??, latest: @autoclosure () -> HandsShot.ImageMap?) -> HandsShot.ImageMap? {
        if let captured { return captured }
        return latest()
    }

    /// A point in the step's space as global display points, or nil outside the window (or, in space image,
    /// outside its latest picture, or with none).
    func mapPoint(_ x: Double, _ y: Double, space: String, bound: Bound, frame: CGRect, captured: HandsShot.ImageMap??) -> CGPoint? {
        guard space == "image" else { return HandsPointer.map(x, y, space: space, in: frame) }
        guard let map = imageMap(bound, captured: captured), let local = map.point(x, y) else { return nil }
        return HandsPointer.map(Double(local.x), Double(local.y), space: "window", in: frame)
    }

    /// The point is on a display.
    static func onDisplay(_ point: CGPoint) -> Bool {
        var count: UInt32 = 0
        return CGGetDisplaysWithPoint(point, 0, nil, &count) == .success && count > 0
    }

    func pointerRead(_ step: JSONObject, bound: Bound, bringForward: Bool, captured: HandsShot.ImageMap?? = nil) -> PointerRead {
        let verb = step.string("do")
        let space = step["space"] as? String ?? "normalized"
        var frame = windowFrame(bound)
        if frame == nil, bringForward, activateWindow(pid: bound.pid, window: bound.id, element: bound.window, allowed: { [gate] in gate.isRunning }) {
            frame = windowFrame(bound)
        }
        var ends: [Any?]
        switch verb {
        case "click_at": ends = [[step["x"] ?? -1, step["y"] ?? -1]]
        case "drag": ends = [step["from"], step["to"]]
        default:
            let points = step["points"] as? [Any] ?? []
            ends = [points.first, points.last]
        }
        let press: JSONObject = ["do": "press"]
        var read = PointerRead(frame: frame)
        for end in ends {
            if let (x, y) = HandsPointer.coordinates(end) {
                // A window that is not on screen cannot be read: ask, rather than press something unseen.
                guard let frame else {
                    read.submit = read.submit ?? ""
                    read.hits.append(HitReport(submitName: ""))
                    continue
                }
                guard let point = mapPoint(x, y, space: space, bound: bound, frame: frame, captured: captured) else { continue }
                // Classify what the gesture will hit, not the bar before it has dodged.
                if bringForward, gate.pillContains(point) {
                    clearPath(HandsPillPlacement.keepOut(target: CGRect(origin: point, size: .zero), path: [point], window: frame))
                }
                let hit = Self.onOwner(bound.pid) { hitAt(point, pid: bound.pid) }
                read.hits.append(hit)
                if read.submit == nil { read.submit = hit.submitName }
            } else if let target = end as? JSONObject, case .node(let node, let ref) = resolve(target, in: bound) {
                // The pointer goes to the control's centre: what is there is what it reaches, a menu or palette
                // over it included.
                guard let box = node.frame else {
                    read.submit = read.submit ?? ""
                    read.hits.append(HitReport(submitName: ""))
                    continue
                }
                let center = CGPoint(x: box.midX, y: box.midY)
                let targetPoint: CGPoint
                if let frame, case .verified(let verified) = verifyAndCorrectPoint(for: node, point: center, bound: bound, windowFrame: frame) {
                    targetPoint = verified
                } else {
                    targetPoint = center
                }
                var hit = Self.onOwner(bound.pid) { hitAt(targetPoint, pid: bound.pid) }
                if hit.submitName == nil, tier(press, node) == "submit" { hit.submitName = node.name }
                if hit.ref == nil, let reached = hit.node, CFEqual(reached.element, node.element) { hit.ref = ref }
                read.hits.append(hit)
                if read.submit == nil { read.submit = hit.submitName }
            }
        }
        return read
    }

    /// What a press at a point lands on: the control (lifted from the text inside it), its ref, whether it sends,
    /// pays or deletes, and the menu it sits in.
    struct HitReport {
        var node: HandsNode?
        var ref: String?
        /// nil: nothing there sends, pays or deletes. A name: that control does. "": it cannot be read.
        var submitName: String?
        var readable = false
        var inMenu = false
        /// The AXMenu the point lies in, if any.
        var menu: AXUIElement?
        var pid: pid_t?
        var windowID: CGWindowID?

        /// The control itself, not only its role and name: another button called the same taking the point after
        /// an Allow is a different target.
        var signature: String { "\(pid ?? 0)|\(windowID ?? 0)|\(node?.axRole ?? "")|\(node?.name ?? "")|\(node.map { CFHash($0.element) } ?? 0)" }

        /// As a step result reports it.
        var json: JSONObject? {
            guard let node else { return nil }
            var out = JSONObject()
            if !node.role.isEmpty { out["role"] = String(node.role.prefix(64)) }
            if !node.name.isEmpty { out["name"] = HandsAX.cap(node.name) }
            if let ref { out["ref"] = ref }
            return out.isEmpty ? nil : out
        }
    }

    /// What a press at this point (global, top-left origin) would land on, asked of the whole system: an open
    /// context menu sits in a pop-up layer above every window, so asking only the window would miss it.
    /// `submitName` nil: nothing there sends, pays or deletes. A name: that control does. "": it cannot be read
    /// (nothing readable, another app's element, or a menu item with no name), so the step asks first. On the
    /// owner thread.
    private func hitAt(_ point: CGPoint, pid: pid_t) -> HitReport {
        let press: JSONObject = ["do": "press"]
        // Always the whole system (menus included). Only Foveo's own sample window, asked from its own main
        // thread, may need its app to answer instead; for any other app no answer means ask.
        guard var element = HandsAX.hit(at: point) ?? (pid == getpid() ? HandsAX.hit(at: point, in: pid) : nil),
              let first = HandsAX.node(element) else { return HitReport(submitName: "") }
        var report = HitReport(readable: true, pid: HandsAX.pid(element), windowID: HandsAX.windowID(element))
        // Something of another app there (a pop-up, a menu, a panel): it is not this window's to classify.
        guard report.pid == pid else {
            report.submitName = ""
            report.node = first
            return report
        }
        var submit: String??
        var readableItem = false
        var unreadable = false
        // The text inside a button or menu item answers first: its control is a parent or two up.
        for _ in 0..<8 {
            // An ancestor that cannot be read might be the button: ask.
            guard let node = HandsAX.node(element) else { unreadable = true; break }
            if report.node == nil, HandsAX.interactive.contains(node.role) { report.node = node }
            if submit == nil, tier(press, node) == "submit" { submit = .some(node.name.isEmpty ? HandsAX.clean(node.said) : node.name) }
            switch node.axRole {
            case "AXMenuItem":
                report.inMenu = true
                // A menu item that says nothing could be anything, Delete included.
                if HandsAX.clean(node.name + " " + node.said).isEmpty { if submit == nil { submit = .some("") } } else { readableItem = true }
            case "AXMenu":
                report.inMenu = true
                report.menu = element
            default: break
            }
            if ["AXWindow", "AXApplication", "AXMenu", "AXMenuBar"].contains(node.axRole) { break }
            guard let up = HandsAX.parent(element) else { break }
            element = up
        }
        report.node = report.node ?? first
        report.windowID = report.node.flatMap { HandsAX.windowID($0.element) } ?? report.windowID
        if let node = report.node { report.ref = refsLock.withLock { refs.register(node) } }
        if let submit { report.submitName = submit }
        else if unreadable { report.submitName = "" }
        // In a menu but on no item Foveo can read (a gap, a custom view): ask.
        else if report.inMenu, !readableItem { report.submitName = "" }
        return report
    }

    /// Bounded post-drag AX settle poll for semantic drags (e.g. 3D Chess piece-drop animations)
    /// when Screen Recording pixel diff is unavailable or inconclusive. Aborts immediately on takeover/pause.
    static func pollPostDragAXSettle(
        timeout: TimeInterval = 1.5,
        interval: TimeInterval = 0.1,
        running: () -> Bool,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        check: () -> String?
    ) -> String? {
        guard running() else { return nil }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        let step = max(0.01, interval)
        while running() {
            if let evidence = check() { return evidence }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            sleep(min(step, remaining))
        }
        return nil
    }

    /// click_at, drag and stroke: real pointer input inside the bound window, brought to the front first.
    /// Every point must fall inside the window and show there (not under another window or Foveo's pill).
    /// The gate is checked before every event, and a pressed button is always released.
    func gesture(_ step: JSONObject, bound: Bound, settle: HandsSettle, quiet: TimeInterval,
                         checkApproval: () -> Outcome? = { nil }) -> Outcome {
        guard canPost else { return Outcome(status: "failed", stop: liveInput ? "needs_accessibility" : "live_input_off") }
        if isSecureInputActive { return Outcome(status: "not_run", stop: "secure_input") }
        let verb = step.string("do")
        let space = step["space"] as? String ?? "normalized"
        // Real pointer input lands on whatever is in front: bring the window there first.
        let front = NSWorkspace.shared.frontmostApplication
        let switchedApp = front?.processIdentifier != bound.pid || windowFrame(bound) == nil
        if switchedApp {
            activateWindow(pid: bound.pid, window: bound.id, element: bound.window, allowed: { [gate] in gate.isRunning })
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
        }
        guard let frame = windowFrame(bound) else { return Outcome(status: "failed", stop: "window_hidden") }
        guard frame == pointerFrame else {
            return Outcome(status: "failed", stop: frame.size == pointerFrame?.size ? "target_changed" : "window_resized")
        }
        // The map this step was classified with (gestures run only inside a run's pointer step).
        let captured = stateLock.withLock { stepImageMap }
        if space == "image", imageMap(bound, captured: captured) == nil {
            return Outcome(status: "failed", stop: "not_supported",
                           detail: "Get a fresh look or proof picture of this window before pointing at pixels.")
        }

        enum MappedPoint {
            case point(CGPoint, node: HandsNode?)
            case missing(isTarget: Bool)
            case rejected(Outcome)
        }

        func mapped(_ value: Any?) -> MappedPoint {
            if let (x, y) = HandsPointer.coordinates(value) {
                guard let pt = mapPoint(x, y, space: space, bound: bound, frame: frame, captured: captured) else {
                    return .missing(isTarget: false)
                }
                return .point(pt, node: nil)
            }
            guard let target = value as? JSONObject, case .node(let node, _) = resolve(target, in: bound), let box = node.frame else {
                return .missing(isTarget: value is JSONObject)
            }
            let center = CGPoint(x: box.midX, y: box.midY)
            guard frame.contains(center) else { return .missing(isTarget: true) }
            switch verifyAndCorrectPoint(for: node, point: center, bound: bound, windowFrame: frame) {
            case .verified(let verified):
                guard frame.contains(verified) else { return .missing(isTarget: true) }
                return .point(verified, node: node)
            case .refused(let refusal):
                return .rejected(refusal)
            }
        }
        var anchors = [CGPoint]()
        var dragFromNode: HandsNode?
        switch verb {
        case "click_at":
            guard let point = mapPoint(HandsValidator.number(step["x"]) ?? -1, HandsValidator.number(step["y"]) ?? -1, space: space, bound: bound,
                                       frame: frame, captured: captured) else {
                return Outcome(status: "failed", stop: "out_of_bounds")
            }
            anchors = [point]
        case "drag":
            let fromMapped = mapped(step["from"])
            let toMapped = mapped(step["to"])
            if case .rejected(let refusal) = fromMapped { return refusal }
            if case .rejected(let refusal) = toMapped { return refusal }
            guard case .point(var from, let fromNode) = fromMapped,
                  case .point(var to, _) = toMapped else {
                let target = [step["from"], step["to"]].contains { $0 is JSONObject && HandsPointer.coordinates($0) == nil }
                return Outcome(status: "failed", stop: target ? "not_found" : "out_of_bounds")
            }
            dragFromNode = fromNode
            // When dragging a slider (by ref/target or starting inside an AXSlider), start on its thumb
            // and map an endpoint inside the same slider into the thumb's active travel range so aiming
            // at e.g. 85% lands accurately instead of overshooting.
            let sliderNode: HandsNode? = {
                if let fromNode, fromNode.role == "slider" { return fromNode }
                return Self.onOwner(bound.pid) {
                    let hit = hitAt(from, pid: bound.pid).node
                    return hit?.role == "slider" ? hit : nil
                }
            }()
            if let sliderNode, let sliderFrame = sliderNode.frame {
                let thumb = Self.onOwner(bound.pid) { Self.sliderThumbFrame(of: sliderNode.element, in: sliderFrame) }
                if let thumb, step["from"] is JSONObject, HandsPointer.coordinates(step["from"]) == nil {
                    from = CGPoint(x: thumb.midX, y: thumb.midY)
                }
                if HandsPointer.coordinates(step["to"]) != nil, sliderFrame.insetBy(dx: -2, dy: -2).contains(to) {
                    to = Self.sliderInsetPoint(to, sliderFrame: sliderFrame, thumbSize: thumb?.size)
                }
            }
            anchors = [from, to]
        default:
            let raw: [Any] = step["points"] as? [Any] ?? []
            var resolved = [CGPoint]()
            for item in raw {
                switch mapped(item) {
                case .point(let pt, _): resolved.append(pt)
                case .rejected(let refusal): return refusal
                case .missing: return Outcome(status: "failed", stop: "out_of_bounds")
                }
            }
            guard resolved.count >= 2 else { return Outcome(status: "failed", stop: "out_of_bounds") }
            anchors = resolved
        }
        // A point on no display (the window runs off the screen there) reaches nothing the person can see.
        if anchors.contains(where: { !Self.onDisplay($0) }) { return Outcome(status: "failed", stop: "off_display") }
        let duration = step["duration_ms"] as? Int ?? (verb == "drag" ? 400 : 600)
        let path = verb == "click_at" ? anchors : HandsPointer.path(through: anchors, count: HandsPointer.samples(duration: duration, points: anchors.count))
        // Everything the pointer will touch must show in this window, or in one of the app's own palettes
        // over it (Freeform's pen tools). Another app's window, or another document or dialog of the same
        // app, covers it: say which, and where.
        let own = self.companions(bound)
        let cover: (CGPoint, [[String: Any]]) -> HandsWindows.Cover = { point, rows in
            let helpers = HandsWindows.panelServiceCompanions(of: frame, rows: rows)
            return HandsWindows.cover(at: point, in: rows, me: getpid(), window: bound.id, pid: bound.pid,
                                      companions: own, panelHelpers: helpers, security: Self.protectedWindow)
        }
        let onScreen = { HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)) }
        // The bar moves out of the pointer's way, and the gate knows where it went, before anything is checked.
        clearPath(HandsPillPlacement.keepOut(target: CGRect(origin: anchors[0], size: .zero), path: path, window: frame))
        var rows = onScreen()
        // Wait cleanly for WindowServer Z-order to settle after switching apps so the first drag/click
        // does not falsely fail `occluded` while the previous app is still moving behind.
        var waitedForZOrder = false
        if switchedApp || (liveInput && NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid) {
            if case .covered = cover(anchors[0], rows) {
                waitedForZOrder = true
                _ = Self.settleZOrder(
                    timeout: 0.4,
                    pollInterval: 0.025,
                    running: { [gate] in gate.isRunning },
                    isFrontmost: { !self.liveInput || NSWorkspace.shared.frontmostApplication?.processIdentifier == bound.pid },
                    checkCover: { cover(anchors[0], onScreen()) },
                    sleep: { Thread.sleep(forTimeInterval: $0) }
                )
                rows = onScreen()
            }
        }
        // If we waited for Z-order to settle, revalidate any semantic targets so a control that moved
        // during the wait is never pressed at stale coordinates.
        if waitedForZOrder {
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            guard windowFrame(bound) == frame else {
                return Outcome(status: "failed", stop: windowFrame(bound)?.size == frame.size ? "target_changed" : "window_resized")
            }
            if verb == "drag" {
                let endpoints: [(Any?, CGPoint)] = [(step["from"], anchors[0]), (step["to"], anchors[1])]
                for (rawEnd, savedPoint) in endpoints where rawEnd is JSONObject && HandsPointer.coordinates(rawEnd) == nil {
                    switch mapped(rawEnd) {
                    case .point(let freshPoint, let freshNode):
                        if freshNode?.role == "slider" { continue }
                        if hypot(freshPoint.x - savedPoint.x, freshPoint.y - savedPoint.y) > 2 {
                            return Outcome(status: "failed", stop: "target_changed")
                        }
                    case .rejected(let refusal): return refusal
                    case .missing: return Outcome(status: "failed", stop: "target_changed")
                    }
                }
            }
        }
        for point in path {
            if gate.pillContains(point) { return Outcome(status: "failed", stop: "occluded", detail: "Foveo's pill covers part of that path.") }
            switch cover(point, rows) {
            case .clear: continue
            case .security:
                let blocker = HandsWindows.securityBlocker(at: point, in: rows, me: getpid(), window: bound.id, security: Self.protectedWindow)
                return Outcome(status: "not_run", stop: "system_security",
                               detail: HandsWindows.describeSecurityBlocker(blocker, over: frame))
            case .covered(let blocker): return Outcome(status: "failed", stop: "occluded", detail: blocker.describe(over: frame, boundPID: bound.pid))
            case .missing: return Outcome(status: "failed", stop: "window_hidden")
            }
        }
        // And again before every event: a window that opens mid-stroke stops it, and the button is released.
        guard pointerRead(step, bound: bound, bringForward: false, captured: captured).signature == pointerSignature else {
            return Outcome(status: "failed", stop: windowFrame(bound)?.size == frame.size ? "target_changed" : "window_resized")
        }
        var geometryFailure: String?
        var securityMidGesture: HandsWindows.Blocker?
        var dispatchedPress = false
        let clear: (CGPoint) -> Bool = { [self, gate] point in
            let rows = onScreen()
            guard let row = rows.first(where: { $0[kCGWindowNumber as String] as? Int == Int(bound.id) }),
                  let rect = row[kCGWindowBounds as String] as? NSDictionary, let now = CGRect(dictionaryRepresentation: rect),
                  now == frame else {
                geometryFailure = windowFrame(bound)?.size == frame.size ? "target_changed" : "window_resized"
                return false
            }
            if gate.pillContains(point) { return false }
            let state = cover(point, rows)
            if state == .security {
                securityMidGesture = HandsWindows.securityBlocker(at: point, in: rows, me: getpid(), window: bound.id, security: Self.protectedWindow)
            }
            return state == .clear
        }
        // What the press lands on, its value, and every element already in the window, so only a change tied to
        // the hit or the path can confirm the gesture.
        let box = path.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }.insetBy(dx: -2, dy: -2)
        let (hit, hitBefore, dragFromBefore, elementsBefore, before, dirtyBefore, passwordMasks) = Self.onOwner(bound.pid) {
            let hit = hitAt(anchors[0], pid: bound.pid)
            let wantsPixels = HandsObserved.usesTargetedPixelDiff(
                verb: verb, axRole: hit.node?.axRole, role: hit.node?.role,
                readable: hit.readable, inMenu: hit.inMenu, bundle: bound.bundle
            )
            let masks = wantsPixels ? secureFieldMasksNow(in: bound) : nil
            return (hit, HandsObserved.HitState.read(hit.node?.element),
                    dragFromNode.map { HandsObserved.DragControlState.read($0.element) },
                    HandsObserved.elements(in: bound.window, box: box),
                    HandsObserved.read(pid: bound.pid, window: bound.window),
                    verb == "stroke" ? HandsObserved.DocumentSaveState.read(window: bound.window) : nil as HandsObserved.DocumentSaveState?,
                    masks)
        }
        let allowPixelDiff = !isSecureInputActive
            && HandsGuard.stop(pid: bound.pid, window: bound.id, title: bound.title, chromeHands: chromeHands) == nil
            && passwordMasks != nil
        let strokeRegion = box.insetBy(dx: -24, dy: -24).intersection(frame)
        let regionBefore: CGImage? = (verb == "stroke" && allowPixelDiff)
            ? HandsShot.captureRegion(window: bound.id, frame: frame, pid: bound.pid, region: strokeRegion, masks: passwordMasks ?? [])
            : nil
        let cropRect: (CGPoint) -> CGRect = { pt in
            CGRect(x: pt.x - 48, y: pt.y - 48, width: 96, height: 96).intersection(frame)
        }
        let pixelRegions: [CGRect] = {
            guard verb != "stroke", allowPixelDiff else { return [] }
            if verb == "click_at", let first = anchors.first { return [cropRect(first)] }
            if verb == "drag", anchors.count >= 2 { return [cropRect(anchors[0]), cropRect(anchors[1])] }
            return []
        }()
        let targetedBefore: [(rect: CGRect, image: CGImage)] = pixelRegions.compactMap { rect in
            guard let img = HandsShot.captureRegion(window: bound.id, frame: frame, pid: bound.pid, region: rect, masks: passwordMasks ?? []) else {
                return nil
            }
            return (rect, img)
        }

        let post: (CGEvent) -> Void = { [weak self, gate] event in
            if [.leftMouseDown, .rightMouseDown].contains(event.type) {
                dispatchedPress = true
                self?.menuWatch.notePress(event.location, pid: bound.pid)
            }
            self?.post(event)
            gate.anchor(event.location)
        }
        // Fire non-blocking visual trail asynchronously (0ms latency tax).
        let cocoaAnchors = anchors.map { pt -> CGPoint in
            let r = Self.cocoa(CGRect(origin: pt, size: .zero))
            return r.origin
        }
        if verb == "click_at", let first = cocoaAnchors.first {
            let chip = step["button"] as? String == "right" ? "Right-click" : (step["clicks"] as? Int == 2 ? "Double-click" : "Click")
            emitTrail(HandsActionTrail(kind: .click(first), label: chip))
        } else if cocoaAnchors.count >= 2 {
            emitTrail(HandsActionTrail(kind: .drag(cocoaAnchors), label: verb == "drag" ? "Drag" : "Stroke"))
        }
        var refused: Outcome?
        func event(_ type: CGEventType, _ point: CGPoint, _ count: Int = 0) -> CGEvent? {
            if type == .leftMouseDown || type == .rightMouseDown {
                let stamp = gate.inputStamp
                if let failure = checkApproval() { refused = failure; return nil }
                // The form read can span a layout update. Check the hit and
                // cover again at each down, including the second click.
                guard pointerRead(step, bound: bound, bringForward: false, captured: captured).signature == pointerSignature,
                      Self.onOwner(bound.pid, { hitAt(point, pid: bound.pid).signature }) == hit.signature,
                      clear(point) else {
                    refused = Outcome(status: "failed", stop: geometryFailure ?? "target_changed")
                    return nil
                }
                guard gate.inputStamp == stamp else {
                    refused = Outcome(status: "failed", stop: "input_during_approval")
                    return nil
                }
                guard gate.isRunning else { return nil }
            }
            return synthetic.mouse(type, at: point, clickState: count)
        }
        let result: HandsPointer.Result
        if verb == "click_at" {
            result = HandsPointer.click(at: anchors[0], clicks: step["clicks"] as? Int ?? 1, right: step["button"] as? String == "right",
                                        interval: 0.03, running: { gate.isRunning }, clear: clear,
                                        event: event, post: post, pause: { Thread.sleep(forTimeInterval: $0) })
        } else {
            let interval = min(0.016, max(0.008, Double(duration) / 1000 / Double(max(1, path.count))))
            result = HandsPointer.press(along: path, interval: interval, running: { gate.isRunning }, clear: clear,
                                        event: { event($0, $1) }, post: post, pause: { Thread.sleep(forTimeInterval: $0) })
        }
        if var refused {
            if case .interrupted = result {
                refused.effect = "sent"
                refused.verification = "dispatch_only"
                refused.detail = "One click was sent. The second was withheld. Check the result before continuing."
            }
            refused.hit = hit.json
            return refused
        }
        var out: Outcome
        switch result {
        case .notStarted: out = Outcome(status: "not_run", interrupted: true)
        case .interrupted: out = Outcome(status: "unknown", interrupted: true)
        case .blocked:
            if let blocker = securityMidGesture {
                let msg = HandsWindows.describeSecurityBlocker(blocker, over: frame)
                if dispatchedPress {
                    out = Outcome(status: "failed", effect: "sent", stop: "system_security",
                                  detail: msg + " Input already started before the alert appeared; check the result before continuing.",
                                  verification: "dispatch_only")
                    out.hit = hit.json
                    return out
                }
                return Outcome(status: "not_run", stop: "system_security", detail: msg)
            }
            if let geometryFailure { return Outcome(status: "failed", stop: geometryFailure, detail: Self.reasonText[geometryFailure]) }
            out = Outcome(status: "failed", stop: "occluded", detail: "Something came over the window during the gesture. Foveo stopped and let go of the button.")
        case .completed:
            settle.wait(quiet: quiet)
            let (hitAfter, dragFromAfter, dragFromGone, elementsAfter, after, dirtyAfter, focusedMatches) = Self.onOwner(bound.pid) {
                (HandsObserved.HitState.read(hit.node?.element),
                 dragFromNode.map { HandsObserved.DragControlState.read($0.element) },
                 dragFromNode.map { HandsAX.isGone($0.element) } ?? false,
                 HandsObserved.elements(in: bound.window, box: box),
                 HandsObserved.read(pid: bound.pid, window: bound.window),
                 verb == "stroke" ? HandsObserved.DocumentSaveState.read(window: bound.window) : nil as HandsObserved.DocumentSaveState?,
                 verb == "stroke" ? (HandsAX.focusedWindow(pid: bound.pid).map { CFEqual($0, bound.window) || HandsAX.windowID($0) == bound.id } == true) : false)
            }
            let pointerEvidence = HandsObserved.pointerEvidence(before: before, after: after, hitBefore: hitBefore, hitAfter: hitAfter,
                                                                createdInPath: HandsObserved.createdInPath(before: elementsBefore, after: elementsAfter))
                ?? HandsObserved.dragControlEvidence(before: dragFromBefore, after: dragFromAfter, isGone: dragFromGone)
            if verb == "stroke" {
                let screenRecording = CGPreflightScreenCaptureAccess()
                var pixelsChanged: Bool?
                if let regionBefore, gate.isRunning {
                    if let regionAfter = HandsShot.captureRegion(window: bound.id, frame: frame, pid: bound.pid, region: strokeRegion, masks: passwordMasks ?? []) {
                        var differed = HandsShot.pixelsDiffer(regionBefore, regionAfter)
                        if !differed, gate.isRunning {
                            Thread.sleep(forTimeInterval: 0.08)
                            if let retryAfter = HandsShot.captureRegion(window: bound.id, frame: frame, pid: bound.pid, region: strokeRegion, masks: passwordMasks ?? []) {
                                differed = HandsShot.pixelsDiffer(regionBefore, retryAfter)
                            }
                        }
                        pixelsChanged = differed
                    }
                }
                let isCanvas = HandsObserved.isNonAXCanvas(axRole: hit.node?.axRole, role: hit.node?.role,
                                                           readable: hit.readable, inMenu: hit.inMenu)
                let evidence = HandsObserved.strokeEvidence(
                    pointerEvidence: pointerEvidence,
                    dirtyBefore: dirtyBefore,
                    dirtyAfter: dirtyAfter,
                    pixelsChanged: pixelsChanged,
                    screenRecordingAvailable: screenRecording,
                    completedCleanly: true,
                    interrupted: !gate.isRunning,
                    targetVerifiedFocused: frontmostMatches(bound) && focusedMatches,
                    isNonAXCanvas: isCanvas
                )
                out = Outcome.read(evidence, interrupted: !gate.isRunning)
            } else {
                var resolvedEvidence = pointerEvidence
                if resolvedEvidence == nil, !targetedBefore.isEmpty, gate.isRunning, !isSecureInputActive {
                    var persistentChange = false
                    for (rect, imgBefore) in targetedBefore {
                        guard gate.isRunning, !isSecureInputActive else { break }
                        guard let firstAfter = HandsShot.captureRegion(window: bound.id, frame: frame, pid: bound.pid, region: rect, masks: passwordMasks ?? []) else {
                            continue
                        }
                        let firstDiff = HandsShot.lumaPixelsDiffer(imgBefore, firstAfter, deltaThreshold: 14, minChangedPixels: 6)
                        if firstDiff {
                            // Second sample 80ms later confirms persistence (avoids blinking-caret false positives).
                            Thread.sleep(forTimeInterval: 0.08)
                            guard gate.isRunning, !isSecureInputActive else { break }
                            if let secondAfter = HandsShot.captureRegion(window: bound.id, frame: frame, pid: bound.pid, region: rect, masks: passwordMasks ?? []),
                               HandsShot.lumaPixelsDiffer(imgBefore, secondAfter, deltaThreshold: 14, minChangedPixels: 6) {
                                persistentChange = true
                                break
                            }
                        } else {
                            // One delayed retry for async canvas/3D render frames, followed by a
                            // second sample 80ms later to confirm persistence before reporting confirmed.
                            Thread.sleep(forTimeInterval: 0.08)
                            guard gate.isRunning, !isSecureInputActive else { break }
                            if let secondAfter = HandsShot.captureRegion(window: bound.id, frame: frame, pid: bound.pid, region: rect, masks: passwordMasks ?? []),
                               HandsShot.lumaPixelsDiffer(imgBefore, secondAfter, deltaThreshold: 14, minChangedPixels: 6) {
                                Thread.sleep(forTimeInterval: 0.08)
                                guard gate.isRunning, !isSecureInputActive else { break }
                                if let thirdAfter = HandsShot.captureRegion(window: bound.id, frame: frame, pid: bound.pid, region: rect, masks: passwordMasks ?? []),
                                   HandsShot.lumaPixelsDiffer(imgBefore, thirdAfter, deltaThreshold: 14, minChangedPixels: 6) {
                                    persistentChange = true
                                    break
                                }
                            }
                        }
                    }
                    if persistentChange { resolvedEvidence = "display_changed" }
                }
                // For semantic drags (e.g. 3D Chess piece moves whose drop animation updates AX labels
                // ~1s after mouseUp), poll AX briefly when Screen Recording pixel diff was unavailable
                // or inconclusive. Aborts immediately on takeover/pause.
                if resolvedEvidence == nil, verb == "drag", let sourceNode = dragFromNode,
                   gate.isRunning, !gate.recentInput {
                    resolvedEvidence = Self.pollPostDragAXSettle(
                        timeout: 1.5,
                        interval: 0.1,
                        running: { [gate] in gate.isRunning && !gate.recentInput }
                    ) {
                        Self.onOwner(bound.pid) {
                            guard gate.isRunning, !gate.recentInput else { return nil }
                            let nowDrag = HandsObserved.DragControlState.read(sourceNode.element)
                            if let ev = HandsObserved.dragControlEvidence(
                                before: dragFromBefore,
                                after: nowDrag,
                                isGone: HandsAX.isGone(sourceNode.element)
                            ) {
                                return ev
                            }
                            guard gate.isRunning, !gate.recentInput else { return nil }
                            let nowHit = HandsObserved.HitState.read(hit.node?.element)
                            let nowObserved = HandsObserved.read(pid: bound.pid, window: bound.window)
                            guard gate.isRunning, !gate.recentInput else { return nil }
                            return HandsObserved.pointerEvidence(
                                before: before,
                                after: nowObserved,
                                hitBefore: hitBefore,
                                hitAfter: nowHit,
                                createdInPath: false
                            )
                        }
                    }
                }
                out = Outcome.read(resolvedEvidence, interrupted: !gate.isRunning)
            }
        }
        out.hit = hit.json
        return out
    }
}
