import AppKit
import ApplicationServices

extension HandsMacExecutor {
    func look(_ input: JSONObject, agent: String?, session: Int, retrying previous: Bound? = nil) throws -> JSONObject {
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
               Self.onOwner(bound.pid, { previous.attached(bound) && !HandsWindows.sheetElements(of: previous.sheet).isEmpty }) {
                pendingSheet = previous.sheet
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
        let beforeSize = windowFrame(bound)?.size
        let maxChars = (input["max_tokens"] as? Int ?? 1200) * 4
        let pictureOnly = input.string("detail") == "image"
        let result: Outline
        if let path = input["menu_path"] as? [String] {
            guard scope == nil, input["find"] == nil, !pictureOnly else { throw Failure(code: "invalid_input") }
            let items = try Self.onOwner(bound.pid) { () -> HandsApplicationMenu.Items in
                guard menuWindow(bound) else { return .failure(Failure(code: "focus_elsewhere")) }
                let choices = HandsApplicationMenu.choices(pid: bound.pid, path: path)
                guard menuWindow(bound) else { return .failure(Failure(code: "focus_elsewhere")) }
                return choices
            }.get()
            let lines = items.map { $0.name + ($0.children.isEmpty ? "" : " ›") + ($0.enabled ? "" : " (disabled)") }
            let text = lines.joined(separator: "\n")
            result = Outline(text: HandsAX.cap(text, maxChars), partial: text.utf16.count > maxChars, size: beforeSize)
        } else {
            result = pictureOnly ? Outline(text: "", partial: false, size: windowFrame(bound)?.size) : outline(bound, scope: scope, find: input["find"] as? String, match: HandsText.Mode(input["match"]),
                             full: input.string("detail") == "full", maxChars: maxChars)
        }
        let generation = refsLock.withLock { refs.generation }
        var out: JSONObject = ["generation": generation, "binding": bound.binding, "outline": result.text]
        if result.partial { out["partial"] = true }
        if result.truncated { out["truncated"] = true }
        if let size = result.size {
            out["width"] = Int(size.width.rounded())
            out["height"] = Int(size.height.rounded())
        }
        let request = HandsShot.Request(input["image"]) ?? (pictureOnly ? .window : nil)
        var captured: HandsShot.Shot?
        if let request {
            switch picture(bound, request) {
            case .success(let shot):
                out["image"] = shot.url
                out["image_meta"] = shot.meta
                captured = shot
            case .failure(let failure): out["outline"] = result.text + "\n" + failure.note
            }
        }
        let afterSize = windowFrame(bound)?.size
        let stable = beforeSize == afterSize && (captured == nil || captured?.window == afterSize)
        try stateLock.withLock {
            guard session == ends else { throw Failure(code: "session_ended") }
            let old = observations[bound.id]?.matching(bound)
            let kept = request == nil && old?.size == afterSize ? old?.picture : nil
            var panel = inspectPanel ? bound.panel : old?.panel
            if let pendingSheet, var parent = old?.panel, CFEqual(parent.sheet, pendingSheet), parent.location == nil {
                parent.needsLook = true
                panel = parent
            }
            observations[bound.id] = Observation(pid: bound.pid, window: bound.window, size: stable ? afterSize : .zero,
                generation: generation, picture: stable ? captured.map { Picture(map: $0.map) } ?? kept : nil, panel: panel)
        }
        if !stable {
            // A passive semantic read can straddle the handback animation.
            // Re-read once in the same window, never repeat input or a picture.
            if previous == nil, request == nil, input["menu_path"] == nil {
                var same = input
                same["target"] = "window:\(bound.id)"
                return try look(same, agent: agent, session: session, retrying: bound)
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
    func picture(_ bound: Bound, _ request: HandsShot.Request) -> Result<HandsShot.Shot, HandsShot.Failure> {
        // Accessibility can return a complete toolbar and no page, or omit a
        // painted aria-hidden input. Only the browser executor can check the DOM.
        guard !Self.webBrowsers.contains(bound.bundle), !isChromium(bound.pid) else { return .failure(.webContent) }
        guard let frame = windowFrame(bound) else { return .failure(.notOnScreen) }
        var crop: CGRect?
        if case .crop(let ref) = request {
            guard case .success(let node) = Self.onOwner(bound.pid, { resolveRefNow(ref, in: bound) }), let box = node.frame else {
                return .failure(.cropGone)
            }
            crop = box
        }
        guard let area = HandsShot.area(window: frame, crop: crop) else { return .failure(.cropGone) }
        struct Coverage: Equatable {
            var masks = [CGRect]()
            var windows = Set<CGWindowID>()
            var menuFrames = [CGRect]()
        }
        // Re-read the same roots before encoding. A late web view, changed
        // field, incomplete walk or moved palette invalidates the entire frame.
        func coverage() -> Result<Coverage, HandsShot.Failure> {
            Self.onOwner(bound.pid) {
                var found = Coverage()
                let palettes = palettesNow(bound)
                let menus = menusNow(bound)
                found.windows = Set([bound.id] + palettes.map(\.id))
                for menu in menus {
                    guard let origin = HandsAX.point(HandsAX.attribute(menu, kAXPositionAttribute)),
                          let size = HandsAX.size(HandsAX.attribute(menu, kAXSizeAttribute)) else { return .failure(.menuUnavailable) }
                    found.menuFrames.append(CGRect(origin: origin, size: size))
                }
                for root in [bound.window] + palettes.map(\.element) + menus {
                    var unsafe: HandsShot.Failure?
                    let cut = HandsAX.walk(root, budget: 1, maxNodes: 20_000, strict: true, includeOffscreen: true) { node, _, _ in
                        if ["AXWebArea", "AXWebView"].contains(node.axRole) { unsafe = .webContent }
                        if node.secure {
                            if let box = node.frame, !box.isEmpty { found.masks.append(box) }
                            else { unsafe = .unchecked }
                        }
                        return unsafe == nil
                    }
                    if let unsafe { return .failure(unsafe) }
                    if cut { return .failure(.unchecked) }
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
        return HandsShot.capture(window: bound.id, frame: frame, generation: generation, pid: bound.pid, windows: checked.windows.union(menus),
                                 area: area, masks: checked.masks) {
            windowFrame(bound) == frame && (try? coverage().get()) == checked
        }
    }
}
