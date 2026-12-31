import AppKit
import ApplicationServices

extension HandsMacExecutor {
    func look(_ input: JSONObject, agent: String?, session: Int, revisionScope: String? = nil, retrying previous: Bound? = nil) throws -> JSONObject {
        guard stateLock.withLock({ ends == session }) else { throw Failure(code: "session_ended") }
        if previous == nil { report(.touch(agent: agent), during: session) }
        var bound = try bind(input["target"] as? String, bringForward: false, reading: input["menu_path"] == nil)
        if let previous, previous.pid != bound.pid || previous.id != bound.id || !CFEqual(previous.window, bound.window) {
            throw Failure(code: "window_changed")
        }
        let inspectPanel = input["menu_path"] == nil && input.string("detail") != "image" && input["scope"] == nil
        var pendingSheet: AXUIElement?
        if inspectPanel {
            let previous = stateLock.withLock { observations[bound.id]?.matching(bound)?.panel }
            bound.panel = Self.onOwner(bound.pid) { SavePanel.read(bound, previous: previous) }
            // A look may race the picker opening. Preserve the same parent
            // for the next look, without permitting input into an unknown child.
            if bound.panel == nil, let previous, previous.location == nil,
               Self.onOwner(bound.pid, {
                   let nested = HandsWindows.sheetElements(of: previous.sheet)
                   return previous.attached(bound) && !nested.isEmpty && !(nested.count == 1 && SavePanel.isAlertSheet(nested[0]))
               }) {
                pendingSheet = previous.sheet
            }
            if bound.panel == nil && pendingSheet == nil {
                bound.attachedSheet = Self.onOwner(bound.pid) { AttachedSheet.read(bound) }
            }
        }
        noteUse(bound, acting: false)
        if previous == nil { report(.looking(app: bound.app, planning: false, agent: agent), during: session) }
        defer { if previous == nil { report(.lookDone, during: session) } }
        var scope: AXUIElement?
        if let ref = input["scope"] as? String {
            switch Self.onOwner(bound.pid, { resolveRefNow(ref, in: bound) }) {
            case .success(let node): scope = node.element
            case .failure(let failure): throw Failure(code: failure.rawValue)
            }
        }
        let epoch = stateLock.withLock { visualEpoch }
        let beforeSize = windowFrame(bound)?.size
        let maxChars = (input["max_tokens"] as? Int ?? 1200) * 4
        let pictureOnly = input.string("detail") == "image"
        let result: Outline
        if let path = input["menu_path"] as? [String] {
            guard scope == nil, input["find"] == nil, !pictureOnly else { throw Failure(code: "invalid_input") }
            let frontApp = NSWorkspace.shared.frontmostApplication
            let items = try Self.onOwner(bound.pid) { () -> HandsApplicationMenu.Items in
                guard menuWindow(bound) else { return .failure(Failure(code: "focus_elsewhere")) }
                let choices = HandsApplicationMenu.choices(pid: bound.pid, path: path)
                guard menuWindow(bound) else { return .failure(Failure(code: "focus_elsewhere")) }
                return choices
            }.get()
            var lines = items.map { $0.name + ($0.children.isEmpty ? "" : " ›") + ($0.enabled ? "" : " (disabled)") }
            if let frontApp, frontApp.processIdentifier != bound.pid {
                let frontName = HandsAX.clean(frontApp.localizedName ?? "another app", 60)
                lines.insert("(Notice: app_not_frontmost - \(bound.app) is not frontmost; in front: \(frontName). Menu items may be stale or disabled until \(bound.app) is active.)", at: 0)
            }
            let text = lines.joined(separator: "\n")
            result = Outline(text: HandsAX.cap(text, maxChars), partial: text.utf16.count > maxChars, size: beforeSize)
        } else {
            result = pictureOnly ? Outline(text: "", partial: false, size: windowFrame(bound)?.size) : outline(bound, scope: scope, find: input["find"] as? String, match: HandsText.Mode(input["match"]),
                             full: input.string("detail") == "full", maxChars: maxChars, visual: input["visual"] != nil)
        }
        let generation = refsLock.withLock { refs.generation }
        var out: JSONObject = ["generation": generation, "binding": bound.binding, "outline": result.text]
        if result.partial { out["partial"] = true }
        if result.truncated { out["truncated"] = true }
        if let size = result.size {
            out["width"] = Int(size.width.rounded())
            out["height"] = Int(size.height.rounded())
        }
        let marks = input.string("visual") == "marks"
        let includeImage = marks || pictureOnly || HandsShot.Request(input["image"]) != nil
        let visual: HandsVision.Request? = input["visual"] == nil || result.partial || result.truncated ? nil :
            .init(candidates: result.candidates, marks: marks, budget: maxChars - result.text.utf16.count)
        let repair = visual?.candidates.contains(where: { $0.unnamed }) == true
        let request = HandsShot.Request(input["image"]) ?? (includeImage || repair ? .window : nil)
        var captured: HandsShot.Shot?
        if let request {
            switch picture(bound, request, visual: visual, started: epoch) {
            case .success(let shot):
                if includeImage {
                    out["image"] = shot.url
                    out["image_meta"] = shot.meta
                    captured = shot
                    if shot.masking == "best_effort" {
                        let web = Self.webBrowsers.contains(bound.bundle) || isChromium(bound.pid)
                        let note = web
                            ? "(Image masking: best-effort Accessibility masking applied; DOM-level masking is available via Foveo for Chrome.)"
                            : "(Image masking: best-effort Accessibility masking applied because the window tree exceeded the walk budget.)"
                        out["outline"] = (out.string("outline").isEmpty ? "" : out.string("outline") + "\n") + note
                    }
                }
                if !shot.hints.isEmpty { out["visual_hints"] = shot.hints }
            case .failure(let failure): out["outline"] = result.text + "\n" + failure.note
            }
        }
        let afterSize = windowFrame(bound)?.size
        let stable = beforeSize == afterSize && (captured == nil || captured?.window == afterSize)
        try stateLock.withLock {
            guard session == ends else { throw Failure(code: "session_ended") }
            guard epoch == visualEpoch else { throw Failure(code: "interrupted") }
            let old = observations[bound.id]?.matching(bound)
            let kept = !includeImage && old?.size == afterSize ? old?.picture : nil
            var panel = inspectPanel ? bound.panel : old?.panel
            if let pendingSheet, var parent = old?.panel, CFEqual(parent.sheet, pendingSheet), parent.location == nil {
                parent.needsLook = true
                panel = parent
            }
            let attachedSheet = panel == nil ? (inspectPanel ? bound.attachedSheet : old?.attachedSheet) : nil
            var history = old?.history ?? []
            if let revisionScope {
                var query = input
                query["since_revision"] = nil
                query["image"] = nil
                query["visual"] = input["visual"] == nil ? nil : "visual"
                let key = revisionScope + HandsCanonical.encode(query)
                out["view"] = "full"
                var omissions = [String]()
                if result.partial || result.truncated { omissions.append("partial") }
                if input["visual"] != nil, out["visual_hints"] == nil { omissions.append("visual_unavailable") }
                if stable, !pictureOnly, input["menu_path"] == nil, let fresh = HandsRevision(result, scope: key) {
                    if input["visual"] == nil, request == nil, let base = input["since_revision"] as? String,
                       let delta = fresh.changes(from: history.first { $0.id == base }, budget: result.text.utf16.count) {
                        out["outline"] = delta
                        out["base_revision"] = base
                        out["view"] = "delta"
                    }
                    out["revision"] = fresh.id
                    history = Array((history + [fresh]).suffix(2))
                } else { history.removeAll() }
                if input["since_revision"] != nil, out.string("view") != "delta" { omissions.append("base_unavailable") }
                out["omissions"] = omissions
            }
            observations[bound.id] = Observation(pid: bound.pid, window: bound.window, size: stable ? afterSize : .zero,
                generation: generation, picture: stable ? captured.map { Picture(map: $0.map) } ?? kept : nil, panel: panel, attachedSheet: attachedSheet, history: history)
        }
        if !stable {
            // A passive semantic read can straddle the handback animation.
            // Re-read once in the same window, never repeat input or a picture.
            if previous == nil, request == nil, input["menu_path"] == nil {
                var same = input
                same["target"] = "window:\(bound.id)"
                return try look(same, agent: agent, session: session, revisionScope: revisionScope, retrying: bound)
            }
            throw Failure(code: afterSize == nil ? "window_not_visible" : "window_resized")
        }
        if let overlay = overlay(bound) { out["overlays"] = [overlay] }
        return out
    }

    /// The session bar where it covers the window, in points from the window's top-left, so an agent reading
    /// a picture knows what is Foveo's.
    func overlay(_ bound: Bound) -> JSONObject? {
        guard let pill = gate.pillFrame, let window = windowFrame(bound) else { return nil }
        let over = pill.intersection(window)
        guard !over.isNull, over.width > 0, over.height > 0 else { return nil }
        let rect: JSONObject = ["x": Double(over.minX - window.minX), "y": Double(over.minY - window.minY),
                                "width": Double(over.width), "height": Double(over.height)]
        return ["kind": "foveo_pill", "rect": rect]
    }

    /// The window (or a crop around one ref) as a JPEG data URL, password fields blacked out.
    /// Hard stops (password managers, security prompts, Foveo UI, active secure_input) never capture.
    /// Web browsers and large/busy native windows (such as Finder) use a bounded Accessibility walk to mask
    /// every visible secure field and return honest `masking: "best_effort"` metadata.
    func picture(_ bound: Bound, _ request: HandsShot.Request, visual: HandsVision.Request? = nil, started: Int? = nil) -> Result<HandsShot.Shot, HandsShot.Failure> {
        guard !isSecureInputActive,
              HandsGuard.stop(pid: bound.pid, window: bound.id, title: bound.title, chromeHands: chromeHands) == nil else {
            return .failure(.unchecked)
        }
        guard let frame = windowFrame(bound) else { return .failure(.notOnScreen) }
        var crop: CGRect?
        if case .crop(let ref) = request {
            guard case .success(let node) = Self.onOwner(bound.pid, { resolveRefNow(ref, in: bound) }), let box = node.frame else {
                return .failure(.cropGone)
            }
            crop = box
        }
        guard let area = HandsShot.area(window: frame, crop: crop) else { return .failure(.cropGone) }
        let isBrowser = Self.webBrowsers.contains(bound.bundle) || isChromium(bound.pid)
        struct Coverage: Equatable {
            var masks = [CGRect]()
            var windows = Set<CGWindowID>()
            var menuFrames = [CGRect]()
            var bestEffort = false
        }
        func coverage() -> Result<Coverage, HandsShot.Failure> {
            Self.onOwner(bound.pid) {
                var found = Coverage(bestEffort: isBrowser)
                let palettes = palettesNow(bound)
                let menus = menusNow(bound)
                found.windows = Set([bound.id] + palettes.map(\.id).filter { $0 != 0 })
                for menu in menus {
                    guard let origin = HandsAX.point(HandsAX.attribute(menu, kAXPositionAttribute)),
                          let size = HandsAX.size(HandsAX.attribute(menu, kAXSizeAttribute)) else { return .failure(.menuUnavailable) }
                    found.menuFrames.append(CGRect(origin: origin, size: size))
                }
                for root in [bound.window] + palettes.map(\.element) + menus {
                    var failed: HandsShot.Failure?
                    let walk = HandsAX.walkDetailed(root, budget: isBrowser ? 0.6 : 0.9, maxNodes: 20_000, strict: true, includeOffscreen: true) { node, _, _ in
                        if ["AXWebArea", "AXWebView"].contains(node.axRole) { found.bestEffort = true }
                        if node.secure {
                            if let box = node.frame, !box.isEmpty { found.masks.append(box) }
                            else { failed = .unchecked }
                        }
                        return failed == nil
                    }
                    if let failed { return .failure(failed) }
                    if walk.unreadable {
                        return .failure(.unchecked)
                    }
                    if walk.capped {
                        found.bestEffort = true
                    }
                }
                return .success(found)
            }
        }
        let checked: Coverage
        switch coverage() {
        case .failure(let reason): return .failure(reason)
        case .success(let found): checked = found
        }
        guard CGPreflightScreenCaptureAccess() else { return .failure(.screenRecording) }
        // The app's own open context or pop-up menus over the area are in the picture too: they show on screen.
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let visibleMenus = checked.menuFrames.filter { area.intersects($0) }
        let menus = HandsShot.menuWindows(rows, pid: bound.pid, area: area, menus: visibleMenus)
        guard menus.count == visibleMenus.count else { return .failure(.menuUnavailable) }
        let generation = refsLock.withLock { refs.generation }
        let epoch = started ?? stateLock.withLock { visualEpoch }
        func valid() -> Bool {
            !isSecureInputActive && stateLock.withLock { epoch == visualEpoch } &&
                refsLock.withLock { refs.generation == generation }
        }
        let eligible = !checked.bestEffort && checked.menuFrames.isEmpty && checked.windows.count == 1 ? visual : nil
        func sameCandidates() -> Bool {
            guard let eligible else { return true }
            return Self.onOwner(bound.pid) {
                eligible.candidates.allSatisfy { candidate in
                    guard candidate.ref.hasPrefix("g\(generation):"),
                          let fresh = refsLock.withLock({ refs.current(candidate.ref) }), owns(fresh.element, in: bound),
                          fresh.frame == candidate.box, fresh.axRole == "AXButton", !fresh.secure,
                          fresh.enabled, fresh.name.isEmpty == candidate.unnamed, !Self.inWebArea(fresh.element),
                          !settable(fresh.element, kAXValueAttribute) else { return false }
                    return true
                }
            }
        }
        guard valid(), sameCandidates() else { return .failure(.unchecked) }
        let masking = checked.bestEffort ? "best_effort" : "verified"
        return HandsShot.capture(window: bound.id, frame: frame, generation: generation, pid: bound.pid, windows: checked.windows.union(menus),
                                 area: area, masks: checked.masks, masking: masking, visual: eligible, valid: valid) {
            guard valid(), windowFrame(bound) == frame, sameCandidates() else { return false }
            guard let after = try? coverage().get() else { return false }
            if !checked.bestEffort { return after == checked }
            // Best-effort recheck: window set and menus match, and no new unmasked secure field appeared.
            return after.windows == checked.windows && after.menuFrames == checked.menuFrames &&
                after.masks.allSatisfy { box in checked.masks.contains { $0.insetBy(dx: -2, dy: -2).contains(box) } }
        }
    }

    /// Bounded read of visible secure field rects in `bound.window` (on owner thread) so targeted
    /// pixel-diff crops skip any area overlapping a password field. Returns `nil` if an unreadable
    /// secure field exists (fail-closed: caller skips pixel capture).
    func secureFieldMasksNow(in bound: Bound) -> [CGRect]? {
        var masks = [CGRect]()
        var unreadableSecure = false
        let walk = HandsAX.walkDetailed(bound.window, budget: 0.12, maxNodes: 2000, strict: true, includeOffscreen: false) { node, _, _ in
            if node.secure {
                if let box = node.frame, !box.isEmpty { masks.append(box) }
                else { unreadableSecure = true }
            }
            return !unreadableSecure
        }
        if unreadableSecure || walk.unreadable || walk.capped { return nil }
        return masks
    }

    func appendProof(to reply: inout JSONObject, plan: JSONObject, status: String, live: Bound?,
                     bound: Bound?, handback: Bool, observed: [CGWindowID: Observation]) {
        let completed = ["done", "unconfirmed"].contains(status)
        if plan.string("proof") == (completed ? "final" : "on_stop") {
            guard let live, !handback, gate.isRunning, !isSecureInputActive, completed || status == "stopped",
                  HandsGuard.stop(pid: live.pid, window: live.id, title: live.title, chromeHands: chromeHands) == nil else {
                if let bound {
                    stateLock.withLock {
                        if ends == planEnds, observations[bound.id]?.picture?.id == observed[bound.id]?.picture?.id {
                            observations[bound.id]?.picture = nil
                        }
                    }
                }
                reply["proof_error"] = "No safe window available for a picture."
                return
            }
            // A concurrent look or session end wins over an in-flight capture.
            let previous = stateLock.withLock { observations[live.id]?.picture?.id }
            switch picture(live, .window) {
            case .success(let shot):
                let stable = windowFrame(live)?.size == shot.window && !isSecureInputActive
                let accepted = stateLock.withLock { () -> Bool in
                    guard ends == planEnds, observations[live.id]?.picture?.id == previous else { return false }
                    guard stable, gate.isRunning else {
                        observations[live.id]?.picture = nil
                        return false
                    }
                    let old = observations[live.id]?.matching(live)
                    observations[live.id] = Observation(pid: live.pid, window: live.window, size: shot.window,
                        generation: shot.map.generation, picture: Picture(map: shot.map), panel: old?.panel, attachedSheet: old?.attachedSheet, history: old?.history ?? [])
                    return true
                }
                guard accepted else {
                    reply["proof_error"] = "Capture interrupted."
                    return
                }
                reply["image"] = shot.url
                reply["image_meta"] = shot.meta
            case .failure(let failure):
                stateLock.withLock {
                    if observations[live.id]?.picture?.id == previous { observations[live.id]?.picture = nil }
                }
                reply["proof_error"] = failure.note
            }
        }
    }

    func finalContext(_ plan: JSONObject, live: Bound?, moved: Bool, unbound: Bool,
                      closedWindow: Bool, before: HandsRevision?) -> String {
        var context = ""
        if let live, plan.string("finish") == "look" || (moved && plan.string("finish") == "diff") {
            // A plan that opened another window reports that window, not a diff against the first one.
            let find = plan["finish_find"] as? String
            let match = HandsText.Mode(plan["finish_match"])
            let beforeRead = gate.observe()
            let input = gate.inputStamp
            let size = windowFrame(live)?.size
            // Bind any open SavePanel during finish: "look" just like look() does, so refs returned by a run
            // work immediately on the next plan without tripping reason: "dialog".
            var inspected = live
            let previousPanel = stateLock.withLock { observations[live.id]?.matching(live)?.panel }
            inspected.panel = Self.onOwner(live.pid) { SavePanel.read(live, previous: previousPanel) }
            var pendingSheet: AXUIElement?
            if inspected.panel == nil, let previousPanel, previousPanel.location == nil,
               Self.onOwner(live.pid, {
                   let nested = HandsWindows.sheetElements(of: previousPanel.sheet)
                   return previousPanel.attached(live) && !nested.isEmpty && !(nested.count == 1 && SavePanel.isAlertSheet(nested[0]))
               }) {
                pendingSheet = previousPanel.sheet
            }
            if inspected.panel == nil && pendingSheet == nil {
                inspected.attachedSheet = Self.onOwner(live.pid) { AttachedSheet.read(live) }
            }
            let fresh = outline(inspected, find: find, match: match, maxChars: 4800)
            let generation = refsLock.withLock { refs.generation }
            if let size, size == windowFrame(live)?.size, !gone(live),
               stateLock.withLock({ ends == planEnds }), beforeRead.state == .running,
               !gate.recentInput, gate.inputStamp == input, gate.observe() == beforeRead {
                stateLock.withLock {
                    let old = observations[live.id]?.matching(live)
                    let keptPicture = old?.size == size ? old?.picture : nil
                    var panel = inspected.panel
                    if let pendingSheet, var parent = old?.panel, CFEqual(parent.sheet, pendingSheet), parent.location == nil {
                        parent.needsLook = true
                        panel = parent
                    }
                    observations[live.id] = Observation(pid: live.pid, window: live.window, size: size,
                                                        generation: generation, picture: keptPicture, panel: panel,
                                                        attachedSheet: panel == nil ? inspected.attachedSheet : nil,
                                                        history: old?.history ?? [])
                }
                context = (moved ? "Now in \(live.app) [window:\(live.id)].\n" : "") + fresh.text
                if fresh.partial { context += "\nThe final look was partial. Missing controls may still be present." }
            } else {
                context = "The work window or focus changed during the final look. Check again before acting."
            }
        } else if let live, plan.string("finish") == "diff" {
            var inspected = live
            let previousPanel = stateLock.withLock { observations[live.id]?.matching(live)?.panel }
            inspected.panel = Self.onOwner(live.pid) { SavePanel.read(live, previous: previousPanel) }
            var pendingSheet: AXUIElement?
            if inspected.panel == nil, let previousPanel, previousPanel.location == nil,
               Self.onOwner(live.pid, {
                   let nested = HandsWindows.sheetElements(of: previousPanel.sheet)
                   return previousPanel.attached(live) && !nested.isEmpty && !(nested.count == 1 && SavePanel.isAlertSheet(nested[0]))
               }) {
                pendingSheet = previousPanel.sheet
            }
            if inspected.panel == nil && pendingSheet == nil {
                inspected.attachedSheet = Self.onOwner(live.pid) { AttachedSheet.read(live) }
            }
            let now = outline(inspected)
            let generation = refsLock.withLock { refs.generation }
            if let size = windowFrame(live)?.size, !gone(live) {
                stateLock.withLock {
                    let old = observations[live.id]?.matching(live)
                    let keptPicture = old?.size == size ? old?.picture : nil
                    var panel = inspected.panel
                    if let pendingSheet, var parent = old?.panel, CFEqual(parent.sheet, pendingSheet), parent.location == nil {
                        parent.needsLook = true
                        panel = parent
                    }
                    observations[live.id] = Observation(pid: live.pid, window: live.window, size: size,
                                                        generation: generation, picture: keptPicture, panel: panel,
                                                        attachedSheet: panel == nil ? inspected.attachedSheet : nil,
                                                        history: old?.history ?? [])
                }
            }
            context = HandsRevision(now, scope: "finish")?.changes(from: before, budget: now.text.utf16.count) ?? now.text
        } else if closedWindow, unbound {
            context = "The window closed. Open one, or name another target, to carry on."
        } else if moved, unbound, plan.string("finish") != "none" {
            context = "No window Foveo can use came forward. Check hands_status for targets."
        }
        return context
    }
}
