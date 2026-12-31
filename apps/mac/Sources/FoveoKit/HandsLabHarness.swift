import AppKit
import ImageIO

/// Real-Accessibility scenarios on the sample form, for the `foveo-hands-lab` test host. They need a
/// launched, running app (macOS only serves a process's Accessibility tree after it finishes launching),
/// which the shared unit-test process must not become, so the tests run them in that small host and check
/// what it reports. Nothing in Foveo for Mac calls this. It lives in FoveoKit because the executor is
/// internal; the host sees only this one entry point.
package enum HandsLabHarness {
    package static let scenarios = ["eight", "look", "guards", "takeover", "stop", "mcp", "open"]
    package static let rehearsalScenarios = ["rehearsal", "rehearsal-untrusted"]
    package static let reliabilityScenarios = ["reliability"]
    package static let auditScenarios = ["audit", "audit-menu"]
    package static let safetyScenarios = ["safety-fill", "safety-menu", "safety-keys"]
    package static let sessionScenarios = ["desktop", "close", "pill-dodge"]
    package static let lookScenarios = ["look-quality", "web-url"]

    @MainActor
    package static func run(_ scenario: String) async -> [String: Any] {
        note([:], "begin \(scenario)")
        do {
            var out = try await body(scenario)
            out["scenario"] = scenario
            return out
        } catch {
            return ["scenario": scenario, "error": String(describing: error)]
        }
    }

    struct Timeout: Error {}

    private static let trailLock = NSLock()
    nonisolated(unsafe) private static var trailLines = [String]()

    /// The last events and results the executor sent, for a scenario that hangs: the host prints them when its
    /// watchdog fires, so a failure says where it stopped.
    package static func trail() -> String { trailLock.withLock { trailLines.suffix(20).joined(separator: " | ") } }

    static func note(_ body: JSONObject, _ what: String) {
        let step = (body["step"] as? Int).map { " \($0)" } ?? ""
        let line = "\(what) \(body.string("kind"))\(step) \(body.string("status")) \(body.string("reason"))"
        trailLock.withLock {
            trailLines.append(line.trimmingCharacters(in: .whitespaces))
            if trailLines.count > 200 { trailLines.removeFirst(100) }
        }
    }

    final class Sink: HandsExecutorSink, @unchecked Sendable {
        private let lock = NSLock()
        private var results = [JSONObject]()
        private var events = [JSONObject]()
        var onEvent: ((JSONObject) -> Void)?

        func result(_ body: JSONObject) {
            HandsLabHarness.note(body["result"] as? JSONObject ?? body, "result")
            lock.withLock { results.append(body) }
        }

        @discardableResult func event(_ body: JSONObject) -> Bool {
            HandsLabHarness.note(body, "event")
            lock.withLock { events.append(body) }
            onEvent?(body)
            return true
        }

        var lastFinished: JSONObject { lock.withLock { events.last { $0.string("kind") == "step.finished" } ?? [:] } }
        var lastQuestion: JSONObject { lock.withLock { events.last { $0.string("kind") == "step.asking" } ?? [:] } }
        var kinds: [String] { lock.withLock { events.map { $0.string("kind") } } }

        /// The next result, waited for on a plain thread (never the main one): for work done while a menu of
        /// this process is open and its tracking loop holds the main thread.
        func nextBlocking(timeout: TimeInterval = 20) throws -> JSONObject {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let first = lock.withLock({ results.isEmpty ? nil : results.removeFirst() }) {
                    return first["result"] as? JSONObject ?? ["error": first.string("error")]
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            throw Timeout()
        }

        func next(timeout: TimeInterval = 20) async throws -> JSONObject {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let first = lock.withLock({ results.isEmpty ? nil : results.removeFirst() }) {
                    return first["result"] as? JSONObject ?? ["error": first.string("error")]
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            throw Timeout()
        }
    }

    @MainActor
    private static func lab() async throws -> HandsLab {
        let lab = HandsLab()
        lab.show()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if HandsWindows.list().contains(where: { $0.id == lab.windowID }),
               HandsWindows.element(for: lab.windowID, pid: getpid()) != nil { return lab }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Timeout()
    }

    @MainActor
    private static func command(_ lab: HandsLab, _ steps: [JSONObject]) -> JSONObject {
        ["id": "c1", "kind": "run", "plan_id": "p_lab", "approval": "builtin", "trust_mode": "confirm_risky", "ask": [Int](),
         "plan": ["target": "window:\(lab.windowID)", "intent": "Fill in the sample", "finish": "none",
                  "steps": steps] as JSONObject]
    }

    private static func effects(_ result: JSONObject) -> [String] {
        (result["steps"] as? [JSONObject] ?? []).map { $0.string("effect") }
    }

    private static func statuses(_ result: JSONObject) -> [String] {
        (result["steps"] as? [JSONObject] ?? []).map { $0.string("status") }
    }

    private static func target(_ role: String, _ name: String) -> JSONObject { ["role": role, "name": name] }

    /// The Settings "Try it on a sample" button, pressed for real: the real rehearsal on the real executor,
    /// started the way Settings starts it, with no waiting for the window first.
    @MainActor
    private static func rehearsal(trusted: Bool) async throws -> [String: Any] {
        let executor = HandsMacExecutor(liveInput: false)
        let rehearsal = HandsRehearsal(executor: executor, trusted: { trusted })
        rehearsal.pause = 50
        var finished: [HandsRehearsalOutcome] = []
        rehearsal.finished = { finished.append($0) }
        rehearsal.start()
        let sample = rehearsal.lab
        let deadline = Date().addingTimeInterval(30)
        while finished.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        return ["status": finished.first?.status ?? "timeout", "reason": finished.first?.reason ?? "",
                "message": finished.first?.message ?? "", "opened_window": sample != nil,
                "name": sample?.name.stringValue ?? "", "email": sample?.email.stringValue ?? "",
                "plan": sample?.plan.titleOfSelectedItem ?? "", "subscribed": sample?.subscribe.state == .on,
                "saves": sample?.saves ?? -1]
    }

    private static func refFor(_ outline: String, _ match: String) -> String {
        let line = outline.split(separator: "\n").first { $0.contains(match) } ?? ""
        return line.range(of: "[g").flatMap { open in line[open.lowerBound...].range(of: "]").map { String(line[line.index(after: open.lowerBound)..<$0.lowerBound]) } } ?? ""
    }

    /// Palettes, sheets, icon-only buttons, rebuilt controls, Return and pictures on a real window.
    @MainActor
    private static func reliability(_ lab: HandsLab, _ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        var out = [String: Any]()
        // A floating palette of the same app, over the window, with a button only its tooltip names.
        let palette = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 140, height: 60), styleMask: [.titled, .utilityWindow, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        palette.isFloatingPanel = true
        palette.title = "Tools"
        palette.isReleasedWhenClosed = false
        let pen = NSButton(title: "", target: nil, action: nil)
        pen.bezelStyle = .regularSquare
        pen.toolTip = "Pen"
        pen.frame = CGRect(x: 20, y: 14, width: 32, height: 32)
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 140, height: 60))
        content.addSubview(pen)
        let snap = NSButton(checkboxWithTitle: "Snap", target: nil, action: nil)
        snap.frame = CGRect(x: 60, y: 16, width: 76, height: 26)
        content.addSubview(snap)
        palette.contentView = content
        palette.setFrameOrigin(CGPoint(x: lab.window.frame.minX + 20, y: lab.window.frame.minY + 20))
        palette.orderFrontRegardless()
        let paletteID = CGWindowID(palette.windowNumber)
        HandsGuard.allowOwn(paletteID, true)
        defer {
            HandsGuard.allowOwn(paletteID, false)
            palette.orderOut(nil)
        }
        let deadline = Date().addingTimeInterval(5)
        let shown = { HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID)).contains { ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) == paletteID } }
        while Date() < deadline, !shown() { try await Task.sleep(nanoseconds: 50_000_000) }
        try await Task.sleep(nanoseconds: 300_000_000)

        // The window list offers the board, not its palette, with its size.
        let targets = executor.targets()
        let mine = targets.first { $0.string("id") == "window:\(lab.windowID)" }
        out["lab_listed"] = mine != nil
        out["lab_width"] = mine?["width"] as? Int ?? -1
        out["palette_listed"] = targets.contains { $0.string("id") == "window:\(paletteID)" }

        // A look: size in the header and the result, the palette as its own section, the tooltip as a name.
        executor.receive(["id": "l1", "kind": "look", "input": ["target": "window:\(lab.windowID)"] as JSONObject])
        let look = try await sink.next()
        let outline = look.string("outline")
        out["outline"] = outline
        out["look_width"] = look["width"] as? Int ?? -1
        out["look_height"] = look["height"] as? Int ?? -1
        out["window_width"] = Int(lab.window.frame.width)
        out["lab_window"] = Int(lab.windowID)

        // A control the app rebuilds between the look and the step: its ref still works.
        let ref = refFor(outline, "button \"Save\"")
        out["save_ref"] = ref
        let rebuilt = NSButton(title: "Save", target: lab.save.target, action: lab.save.action)
        rebuilt.bezelStyle = .push
        HandsLab.link(rebuilt, to: lab.status)
        if let grid = lab.save.superview as? NSGridView, let cell = grid.cell(for: lab.save) { cell.contentView = rebuilt }
        executor.receive(command(lab, [["do": "press", "target": ["ref": ref]]]))
        let pressed = try await sink.next()
        out["rebuilt_status"] = pressed.string("status")
        out["rebuilt_reason"] = pressed.string("reason")
        out["saves_after_rebuilt"] = lab.saves

        // Keep the document binding while acting on its permitted companions.
        let snapRef = refFor(outline, "checkbox \"Snap\"")
        executor.receive(command(window: lab.windowID, plan: "palette-check", [
            ["do": "toggle", "target": ["ref": snapRef], "on": true],
        ]))
        let toggled = try await sink.next()
        out["palette_toggle"] = toggled.string("status")
        out["palette_reason"] = toggled.string("reason")
        out["snap_on"] = snap.state == .on

        // A sheet shows first, apart from the window behind it.
        let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 260, height: 90), styleMask: [.titled], backing: .buffered, defer: false)
        // Titled like TextEdit's Save sheet, so only knowing it is a sheet keeps it out of the window list.
        sheet.title = "Save"
        let carryOn = NSButton(title: "Continue", target: nil, action: nil)
        carryOn.frame = CGRect(x: 145, y: 25, width: 100, height: 32)
        let spacing = NSPopUpButton(frame: CGRect(x: 12, y: 25, width: 120, height: 32), pullsDown: false)
        spacing.addItems(withTitles: ["Narrow", "Wide"])
        spacing.setAccessibilityLabel("Spacing")
        sheet.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 260, height: 90))
        sheet.contentView?.addSubview(carryOn)
        sheet.contentView?.addSubview(spacing)
        lab.window.beginSheet(sheet, completionHandler: nil)
        try await Task.sleep(nanoseconds: 500_000_000)
        executor.receive(["id": "l2", "kind": "look", "input": ["target": "window:\(lab.windowID)"] as JSONObject])
        out["sheet_outline"] = try await sink.next().string("outline")
        // The sheet has a window number of its own. Status never offers it as a window (even where the guard
        // would let it through): the look of the window behind shows it.
        let sheetID = CGWindowID(sheet.windowNumber)
        HandsGuard.allowOwn(sheetID, true)
        defer { HandsGuard.allowOwn(sheetID, false) }
        out["sheet_window_listed"] = executor.targets().contains { $0.string("id") == "window:\(sheetID)" }
        // What the system says about the sheet, for a failure message.
        if let window = HandsWindows.element(for: lab.windowID, pid: getpid()) {
            let found = HandsWindows.sheetElements(of: window)
            out["sheet_debug"] = "ax_sheets=\(found.count) frames=\(found.map { (HandsAX.point(HandsAX.attribute($0, kAXPositionAttribute)), HandsAX.size(HandsAX.attribute($0, kAXSizeAttribute)), HandsAX.windowID($0)) }) "
                + "cg=\(sheet.frame) id=\(sheetID) map=\(HandsWindows.sheets(getpid()))"
        }
        // Refs a run hands back (its finish look, and the fresh refs after a stale one) work in the next run
        // as they are, with no look in between, also inside the sheet.
        func plan(_ id: String, _ steps: [JSONObject], finish: String) -> JSONObject {
            ["id": id, "kind": "run", "plan_id": "p_\(id)", "approval": "builtin", "ask": [Int](),
             "plan": ["target": "window:\(lab.windowID)", "intent": "Answer the sheet", "finish": finish,
                      "steps": steps] as JSONObject]
        }
        let spacingRef = refFor(out.string("sheet_outline"), "combobox \"Spacing\"")
        executor.receive(plan("sheet-choice", [
            ["do": "select", "target": ["ref": spacingRef], "option": "Wide"],
        ], finish: "none"))
        let picked = try await sink.next()
        out["sheet_choice"] = picked.string("status")
        out["sheet_reason"] = picked.string("reason")
        out["spacing"] = spacing.titleOfSelectedItem ?? ""
        out["document_untouched"] = lab.subscribe.state == .off && lab.plan.titleOfSelectedItem == "Basic"
        executor.receive(plan("finish-look", [["do": "wait", "ms": 1]], finish: "look"))
        let finished = try await sink.next()
        let finishRef = refFor(finished.string("context"), "button \"Continue\"")
        out["finish_look_ref"] = finishRef
        executor.receive(plan("finish-ref", [["do": "press", "target": ["ref": finishRef]]], finish: "none"))
        let usedFinish = try await sink.next()
        out["finish_ref_status"] = usedFinish.string("status")
        out["finish_ref_effects"] = effects(usedFinish)
        out["finish_ref_reason"] = usedFinish.string("reason")
        executor.receive(plan("stale", [["do": "press", "target": ["ref": "g1:e999999"]]], finish: "none"))
        let stale = try await sink.next()
        out["stale_reason"] = stale.string("reason")
        let freshRef = refFor(stale.string("context"), "button \"Continue\"")
        out["fresh_ref"] = freshRef
        executor.receive(plan("fresh-ref", [["do": "press", "target": ["ref": freshRef]]], finish: "none"))
        let usedFresh = try await sink.next()
        out["fresh_ref_status"] = usedFresh.string("status")
        out["fresh_ref_effects"] = effects(usedFresh)
        out["fresh_ref_reason"] = usedFresh.string("reason")
        lab.window.endSheet(sheet)
        try await Task.sleep(nanoseconds: 300_000_000)

        // Return in an ordinary field runs as a key (no question); with Send as the default button it asks,
        // and says why.
        var asked = [JSONObject]()
        let lock = NSLock()
        sink.onEvent = { event in
            switch event.string("kind") {
            case "decision.request":
                lock.withLock { asked.append(event) }
                executor.receive(["id": "d", "kind": "decide", "plan_id": "p_lab", "step": event["step"] as? Int ?? 0, "decision": "ask_human"])
            case "step.asking":
                lock.withLock { asked.append(event) }
                executor.answerPressed("skip")
            default: break
            }
        }
        executor.receive(command(lab, [["do": "focus", "target": target("textbox", "Name")], ["do": "key", "key": "Enter"]]))
        let plain = try await sink.next()
        out["plain_asks"] = lock.withLock { asked.count }
        out["plain_reason"] = plain.string("reason")
        rebuilt.title = "Send"
        rebuilt.keyEquivalent = "\r"
        try await Task.sleep(nanoseconds: 200_000_000)
        executor.receive(command(lab, [["do": "focus", "target": target("textbox", "Name")], ["do": "key", "key": "Enter"]]))
        let sending = try await sink.next()
        let asking = lock.withLock { asked.last { $0.string("kind") == "step.asking" } } ?? [:]
        out["send_status"] = sending.string("status")
        out["send_steps"] = statuses(sending)
        out["send_step"] = asking["step"] as? Int ?? -1
        out["send_why"] = asking.string("why")
        out["send_what"] = asking.string("what")
        out["saves_after_send"] = lab.saves
        sink.onEvent = nil
        rebuilt.title = "Save"
        rebuilt.keyEquivalent = ""

        // A picture of the window, password field blacked out, or a plain note saying what to do.
        lab.email.setAccessibilityHelp("Card security code")
        lab.email.stringValue = "private-fixture"
        lab.password.stringValue = "hunter2"
        executor.receive(["id": "l3", "kind": "look", "input": ["target": "window:\(lab.windowID)", "image": true] as JSONObject])
        let pictured = try await sink.next()
        out["payment_hidden"] = !pictured.string("outline").contains("private-fixture") &&
            pictured.string("outline").split(separator: "\n").contains { $0.contains("Email") && $0.contains("secure field") }
        out["picture_screen_recording"] = CGPreflightScreenCaptureAccess()
        out["picture_note"] = pictured.string("outline").split(separator: "\n").last.map(String.init) ?? ""
        if let image = pictured["image"] as? String, let data = Data(base64Encoded: String(image.dropFirst("data:image/jpeg;base64,".count))),
           let decoded = CGImageSourceCreateWithData(data as CFData, nil).flatMap({ CGImageSourceCreateImageAtIndex($0, 0, nil) }) {
            out["picture"] = true
            // The password field's middle, in the picture's pixels (the picture is the window, top-left origin).
            let field = lab.password.convert(lab.password.bounds, to: nil)
            let scale = Double(decoded.width) / Double(lab.window.frame.width)
            let x = Int((field.midX) * scale)
            let y = Int((lab.window.frame.height - field.midY) * scale)
            out["password_brightness"] = brightness(decoded, x: x, y: y)
            let payment = lab.email.convert(lab.email.bounds, to: nil)
            out["payment_brightness"] = brightness(decoded, x: Int(payment.midX * scale),
                                                   y: Int((lab.window.frame.height - payment.midY) * scale))
        } else {
            out["picture"] = false
        }
        lab.password.stringValue = ""
        lab.email.stringValue = ""
        lab.email.setAccessibilityHelp(nil)

        // Exercise the real AX checkbox with a concurrent key routed to a
        // different process. Feed only the event tap observation, never post
        // a test keystroke into another app.
        let gate = executor.gate
        let stamp = gate.inputStamp
        sink.onEvent = { event in
            guard event.string("kind") == "step.started",
                  let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) else { return }
            key.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()) + 1)
            _ = gate.observe(type: .keyDown, event: key)
        }
        let wasOff = lab.subscribe.state == .off
        executor.receive(command(window: lab.windowID, plan: "background-choice", [
            ["do": "toggle", "target": target("checkbox", "Subscribe to updates"), "on": true],
        ]))
        let background = try await sink.next()
        sink.onEvent = nil
        out["background_input"] = gate.inputStamp != stamp
        out["background_toggle"] = background.string("status")
        out["background_changed"] = wasOff && lab.subscribe.state == .on

        // The visible subset reports a field, but the full list is unavailable.
        // A picture must fail before reaching the Screen Recording check.
        let group = IncompleteGroup(frame: NSRect(x: 12, y: 12, width: 160, height: 28))
        group.addSubview(NSSecureTextField(frame: group.bounds))
        lab.window.contentView?.addSubview(group)
        defer { group.removeFromSuperview() }
        executor.receive(["id": "l4", "kind": "look", "input": ["target": "window:\(lab.windowID)", "image": true] as JSONObject])
        let incomplete = try await sink.next()
        out["incomplete_refused"] = incomplete["image"] == nil && incomplete.string("outline").contains("could not read every part")
        return out
    }

    final class IncompleteGroup: NSView {
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .group }
        override func accessibilityChildren() -> [Any]? { nil }
        override func accessibilityVisibleChildren() -> [Any]? { subviews }
    }

    /// A control that counts its presses and can say it is disabled: a gallery tile as SwiftUI reports one.
    final class Tile: NSView {
        var presses = 0
        let title: String
        let tileEnabled: Bool
        init(_ title: String, enabled: Bool, frame: CGRect) {
            self.title = title
            tileEnabled = enabled
            super.init(frame: frame)
        }
        required init?(coder: NSCoder) { nil }
        override func isAccessibilityElement() -> Bool { true }
        override func accessibilityRole() -> NSAccessibility.Role? { .cell }
        var onLabelRead: (() -> Void)?
        override func accessibilityLabel() -> String? {
            onLabelRead?()
            return title
        }
        override func isAccessibilityEnabled() -> Bool { tileEnabled }
        var exposesValue = false
        override func accessibilityValue() -> Any? { exposesValue ? NSNumber(value: presses) : nil }
        override func accessibilityPerformPress() -> Bool { presses += 1; return true }
    }

    /// The audit on a real window: live static text and its changes, long values cut at 200 and marked, one
    /// focused control, a tile SwiftUI calls disabled, a button that takes itself away, a dialog that hands
    /// over to a new window, honest preview tiers, and unknown versus stale refs.
    @MainActor
    private static func audit(_ lab: HandsLab, _ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        var out = [String: Any]()
        let content = try require_(lab.window.contentView)
        let tile = Tile("Board 1", enabled: false, frame: CGRect(x: 8, y: 8, width: 60, height: 24))
        let disabled = NSButton(title: "Archive", target: nil, action: nil)
        disabled.frame = CGRect(x: 76, y: 8, width: 80, height: 24)
        disabled.isEnabled = false
        let vanish = Vanishing(title: "New Board", window: lab.window)
        vanish.button.frame = CGRect(x: 164, y: 8, width: 100, height: 24)
        for view in [tile, disabled, vanish.button] as [NSView] { content.addSubview(view) }
        try await Task.sleep(nanoseconds: 300_000_000)

        // Static text in a compact look: the status line, with its value.
        func look(_ input: JSONObject = [:]) async throws -> JSONObject {
            var body: JSONObject = ["target": "window:\(lab.windowID)"]
            for (key, value) in input { body[key] = value }
            executor.receive(["id": "l", "kind": "look", "input": body])
            return try await sink.next()
        }
        let first = try await look()
        let outline = first.string("outline")
        out["outline"] = outline
        out["status_line"] = outline.split(separator: "\n").first { $0.contains("Not saved yet") }.map(String.init) ?? ""

        // A long value is cut at 200 and says so; detail full shows it whole.
        let long = String(repeating: "Ada Lovelace ", count: 25).trimmingCharacters(in: .whitespaces)
        lab.name.stringValue = long
        let cut = try await look()
        let nameLine = cut.string("outline").split(separator: "\n").first { $0.contains("textbox \"Name\"") }.map(String.init) ?? ""
        out["name_line_truncated"] = nameLine.hasSuffix("truncated") || nameLine.contains(" truncated")
        out["look_truncated"] = cut["truncated"] as? Bool ?? false
        out["full_has_whole"] = try await look(["detail": "full"]).string("outline").contains(long)
        lab.name.stringValue = ""

        // Exactly one focused control: the one that has focus.
        executor.receive(command(lab, [["do": "focus", "target": target("textbox", "Email")]]))
        _ = try await sink.next()
        let focused = try await look().string("outline").split(separator: "\n").filter { $0.hasSuffix(" focused") }
        out["focused_lines"] = focused.map(String.init)

        // Pressing Save changes only static text: the finish diff shows it.
        note([:], "save sample after focus")
        executor.receive(["id": "c", "kind": "run", "plan_id": "p_diff", "approval": "builtin", "ask": [Int](),
                          "plan": ["target": "window:\(lab.windowID)", "intent": "Save", "finish": "diff",
                                   "steps": [["do": "press", "target": target("button", "Save")]]] as JSONObject])
        let firstSave = try await sink.next()
        out["diff_context"] = firstSave.string("context")
        out["first_save_count"] = lab.saves

        // A fresh plan on the same form must see its own edit. Observe the
        // actual button action and the changed static text after each plan.
        var counts = [Int]()
        var messages = [String]()
        for name in ["Ada", "Grace"] {
            guard firstSave.string("status") == "done", lab.saves == counts.count + 1 else { break }
            note([:], "edit sample \(counts.count + 1)")
            executor.receive(command(lab, [["do": "fill", "target": target("textbox", "Name"), "text": name]]))
            guard try await sink.next().string("status") == "done", lab.name.stringValue == name else { break }
            let ref = refFor(try await look().string("outline"), "button \"Save\"")
            note([:], "save edited sample \(counts.count + 1)")
            executor.receive(command(lab, [["do": "press", "target": ["ref": ref]]]))
            let saved = try await sink.next()
            guard saved.string("status") == "done" else { break }
            counts.append(lab.saves)
            messages.append(lab.status.stringValue)
            guard lab.status.stringValue == "Saved for \(name)" else { break }
        }
        out["save_counts"] = counts
        out["save_messages"] = messages

        // A tile reported as disabled still presses; a disabled button does not.
        executor.receive(command(lab, [["do": "press", "target": target("cell", "Board 1")]]))
        let tilePress = try await sink.next()
        out["tile_status"] = tilePress.string("status")
        out["tile_effects"] = effects(tilePress)
        out["tile_presses"] = tile.presses
        // The same tile now publishes its own value. Neither keyboard focus
        // nor the window title, static text or number of windows changes.
        tile.exposesValue = true
        executor.receive(command(lab, [["do": "press", "target": target("cell", "Board 1")]]))
        let updated = try await sink.next()
        out["tile_readback"] = updated.string("status")
        out["tile_evidence"] = firstStep(updated).string("evidence")
        out["tile_total"] = tile.presses
        executor.receive(command(lab, [["do": "press", "target": target("button", "Archive")]]))
        out["disabled_reason"] = try await sink.next().string("reason")

        // A button that takes itself away and moves the view on is a verified press.
        executor.receive(command(lab, [["do": "press", "target": target("button", "New Board")]]))
        let vanished = try await sink.next()
        out["vanish_status"] = vanished.string("status")
        out["vanish_effect"] = (vanished["steps"] as? [JSONObject])?.first?.string("effect") ?? ""
        out["vanish_pressed"] = vanish.pressed
        lab.window.title = "Hands sample"

        // Preview: a named control gets its real tier, a missing one says so, and a send asks.
        let previewed: [JSONObject] = [
            ["do": "press", "target": target("button", "Save")],
            ["do": "press", "target": target("button", "Nowhere")],
            ["do": "fill", "target": target("textbox", "Email"), "text": "x"],
        ]
        executor.receive(["id": "p", "kind": "preview", "plan": ["target": "window:\(lab.windowID)", "intent": "Check", "steps": previewed] as JSONObject])
        let preview = try await sink.next()
        let steps = preview["steps"] as? [JSONObject] ?? []
        out["preview_tiers"] = steps.map { $0.string("tier") }
        out["preview_missing"] = steps.map { $0["missing"] as? Bool ?? false }
        out["preview_names"] = steps.map { $0.string("name") }

        // A ref no look gave is unknown; one whose control went is stale.
        executor.receive(command(lab, [["do": "press", "target": ["ref": "g999999:e1"]]]))
        out["unknown_reason"] = try await sink.next().string("reason")
        let tileRef = refFor(try await look().string("outline"), "cell \"Board 1\"")
        tile.removeFromSuperview()
        try await Task.sleep(nanoseconds: 200_000_000)
        executor.receive(command(lab, [["do": "press", "target": ["ref": tileRef]]]))
        out["stale_reason"] = try await sink.next().string("reason")

        // A dialog whose button closes it and brings up a new window of the same app: the plan carries on there.
        let dialog = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        dialog.title = "Open"
        dialog.isReleasedWhenClosed = false
        let document = HandsLab()
        document.window.title = "Untitled"
        let handover = Handover(dialog: dialog, document: document)
        handover.button.frame = CGRect(x: 90, y: 40, width: 140, height: 32)
        dialog.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 120))
        dialog.contentView?.addSubview(handover.button)
        dialog.center()
        dialog.orderFrontRegardless()
        let dialogID = CGWindowID(dialog.windowNumber)
        HandsGuard.allowOwn(dialogID, true)
        defer {
            HandsGuard.allowOwn(dialogID, false)
            dialog.orderOut(nil)
            document.close()
        }
        let shown = Date().addingTimeInterval(5)
        while Date() < shown, HandsWindows.element(for: dialogID, pid: getpid()) == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        executor.receive(["id": "c", "kind": "run", "plan_id": "p_rebind", "approval": "builtin", "ask": [Int](),
                          "plan": ["target": "window:\(dialogID)", "intent": "New document", "finish": "none",
                                   "steps": [["do": "press", "target": target("button", "New Document")],
                                             ["do": "fill", "target": target("textbox", "Name"), "text": "Ada"]]] as JSONObject])
        let rebound = try await sink.next()
        out["rebind_status"] = rebound.string("status")
        out["rebind_reason"] = rebound.string("reason")
        out["rebind_target"] = (rebound["steps"] as? [JSONObject])?.first?.string("target") ?? ""
        out["document_window"] = "window:\(document.windowID)"
        out["document_name"] = document.name.stringValue

        // A ref from one window never reaches into another: not as `within`, not as a look's scope.
        let saveRef = refFor(try await look().string("outline"), "button \"Save\"")
        let savesBefore = lab.saves
        executor.receive(["id": "c", "kind": "run", "plan_id": "p_cross", "approval": "builtin", "ask": [Int](),
                          "plan": ["target": "window:\(document.windowID)", "intent": "Save", "finish": "none",
                                   "steps": [["do": "press", "target": ["role": "button", "name": "Save", "within": saveRef]]]] as JSONObject])
        out["cross_within"] = try await sink.next().string("reason")
        executor.receive(["id": "l", "kind": "look", "input": ["target": "window:\(document.windowID)", "scope": saveRef] as JSONObject])
        out["cross_scope"] = try await sink.next().string("error")
        out["cross_saved"] = lab.saves != savesBefore
        return out
    }

    /// A button whose action removes it and retitles the window, as Freeform's New Board moves to a board.
    @MainActor
    final class Vanishing: NSObject {
        let button: NSButton
        weak var window: NSWindow?
        var pressed = 0
        init(title: String, window: NSWindow) {
            button = NSButton(title: title, target: nil, action: nil)
            self.window = window
            super.init()
            button.target = self
            button.action = #selector(press)
        }
        @objc func press() {
            pressed += 1
            button.removeFromSuperview()
            window?.title = "Untitled Board"
        }
    }

    /// The Open dialog's New Document: closes the dialog and brings up a new document window.
    @MainActor
    final class Handover: NSObject {
        let button = NSButton(title: "New Document", target: nil, action: nil)
        let dialog: NSWindow
        let document: HandsLab
        init(dialog: NSWindow, document: HandsLab) {
            self.dialog = dialog
            self.document = document
            super.init()
            button.target = self
            button.action = #selector(press)
        }
        @objc func press() {
            dialog.orderOut(nil)
            document.show()
        }
    }

    /// A context menu open over the window: its items in the look, a point on Delete asks first in the preview
    /// and the run alike, a point on an item that says nothing asks too, and an item is pressed by name. The
    /// menu's tracking loop holds the main thread while it is open, so the plans run from a plain thread.
    @MainActor
    private static func auditMenu(_ lab: HandsLab, _ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        let counter = MenuCounter()
        let menu = NSMenu(title: "Context")
        let copy = NSMenuItem(title: "Copy", action: #selector(MenuCounter.copyItem), keyEquivalent: "")
        let delete = NSMenuItem(title: "Delete", action: #selector(MenuCounter.deleteItem), keyEquivalent: "")
        let blank = NSMenuItem(title: "", action: #selector(MenuCounter.blankItem), keyEquivalent: "")
        blank.view = NSView(frame: CGRect(x: 0, y: 0, width: 140, height: 22))
        for item in [copy, delete, blank] { item.target = counter; menu.addItem(item) }
        let windowID = lab.windowID
        let box = MenuBox()
        menu.delegate = box
        let worker = Thread {
            var out = menuChecks(windowID: windowID, executor: executor, sink: sink, counter: counter)
            out["diag_events"] = box.events()
            box.out = out
            // Whatever happened, the menu closes so the main thread carries on.
            HandsMacExecutor.onOwner(getpid()) { menu.cancelTracking() }
            box.done.signal()
        }
        worker.start()
        let content = try require_(lab.window.contentView)
        box.note("active \(NSApp.isActive) key \(lab.window.isKeyWindow)")
        let shown = menu.popUp(positioning: nil, at: CGPoint(x: 24, y: content.bounds.height - 24), in: content)
        box.note("popUp returned \(shown)")
        // Back on the main thread once the menu has closed.
        while box.done.wait(timeout: .now()) == .timedOut { try await Task.sleep(nanoseconds: 50_000_000) }
        var out = box.out
        out["copies"] = counter.copies
        out["deletes"] = counter.deletes
        out["blanks"] = counter.blanks
        return out
    }

    final class MenuBox: NSObject, NSMenuDelegate, @unchecked Sendable {
        var out = [String: Any]()
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var log = [String]()
        private let started = Date()
        func note(_ text: String) {
            let at = String(format: "%.2f", Date().timeIntervalSince(started))
            lock.withLock { log.append("\(at) \(text)") }
        }
        func events() -> [String] { lock.withLock { log } }
        func menuWillOpen(_ menu: NSMenu) { note("menuWillOpen") }
        func menuDidClose(_ menu: NSMenu) { note("menuDidClose") }
    }

    final class MenuCounter: NSObject, @unchecked Sendable {
        var copies = 0, deletes = 0, blanks = 0
        @objc func copyItem() { copies += 1 }
        @objc func deleteItem() { deletes += 1 }
        @objc func blankItem() { blanks += 1 }
    }

    /// Runs on a plain thread while the menu is open.
    private nonisolated static func menuChecks(windowID: CGWindowID, executor: HandsMacExecutor, sink: Sink, counter: MenuCounter) -> [String: Any] {
        var out = [String: Any]()
        do {
            // The menu is open: its items, and where they are.
            var items = [(name: String, frame: CGRect)]()
            let deadline = Date().addingTimeInterval(5)
            while items.isEmpty, Date() < deadline {
                items = HandsMacExecutor.onOwner(getpid()) {
                    HandsAX.openMenus(pid: getpid()).flatMap { menu in
                        (HandsAX.attribute(menu, kAXChildrenAttribute) as? [AXUIElement] ?? []).compactMap { item -> (String, CGRect)? in
                            guard let node = HandsAX.node(item), node.axRole == "AXMenuItem", let frame = node.frame else { return nil }
                            return (node.name, frame)
                        }
                    }
                }
                if items.isEmpty { Thread.sleep(forTimeInterval: 0.05) }
            }
            out["menu_items"] = items.map(\.name)
            if items.isEmpty {
                // Why not: what the app shows Accessibility, what has focus, and what is under the menu's corner.
                out["diag"] = HandsMacExecutor.onOwner(getpid()) { () -> [String] in
                    func chain(_ start: AXUIElement?) -> String {
                        var roles = [String](), current = start
                        for _ in 0..<8 { guard let element = current else { break }
                            roles.append(HandsAX.string(element, kAXRoleAttribute) ?? "-"); current = HandsAX.parent(element) }
                        return roles.joined(separator: ">")
                    }
                    let app = AXUIElementCreateApplication(getpid())
                    let children = (HandsAX.attribute(app, kAXChildrenAttribute) as? [AXUIElement] ?? []).map { HandsAX.string($0, kAXRoleAttribute) ?? "-" }
                    let windows = (HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []).map { window in
                        (HandsAX.string(window, kAXSubroleAttribute) ?? "-") + ":"
                            + (HandsAX.attribute(window, kAXChildrenAttribute) as? [AXUIElement] ?? []).map { HandsAX.string($0, kAXRoleAttribute) ?? "-" }.joined(separator: ",")
                    }
                    var lines = ["children \(children)", "windows \(windows)", "focused \(chain(HandsAX.focusedElement(pid: getpid())))"]
                    if let frame = HandsWindows.list().first(where: { $0.id == windowID })?.bounds {
                        let corner = CGPoint(x: frame.minX + 60, y: frame.minY + 60)
                        lines.append("hit \(chain(HandsAX.hit(at: corner)))")
                        lines.append("hit-app \(chain(HandsAX.hit(at: corner, in: getpid())))")
                        if let item = HandsAX.hit(at: corner), let menu = HandsAX.parent(item), let host = HandsAX.parent(menu) {
                            lines.append("menu window \(HandsAX.string(host, kAXSubroleAttribute) ?? "-") id \(HandsAX.windowID(host).map(String.init) ?? "-")")
                        }
                    }
                    return lines
                }
            }
            guard let window = HandsWindows.list().first(where: { $0.id == windowID })?.bounds, items.count >= 3 else {
                out["error"] = "menu did not open"
                return out
            }
            func point(_ index: Int) -> JSONObject {
                let frame = items[index].frame
                return ["do": "click_at", "x": Double(frame.midX - window.minX), "y": Double(frame.midY - window.minY), "space": "window"]
            }
            out["hit_role"] = HandsMacExecutor.onOwner(getpid()) {
                let frame = items[1].frame
                return (HandsAX.hit(at: CGPoint(x: frame.midX, y: frame.midY)) ?? HandsAX.hit(at: CGPoint(x: frame.midX, y: frame.midY), in: getpid()))
                    .flatMap { HandsAX.node($0)?.axRole } ?? ""
            }

            // The look shows the open menu first, with its items.
            executor.receive(["id": "l", "kind": "look", "input": ["target": "window:\(windowID)"] as JSONObject])
            out["outline"] = try sink.nextBlocking().string("outline")

            // Preview: Delete under the point asks; the item that says nothing asks; Copy does not.
            executor.receive(["id": "p", "kind": "preview", "plan": ["target": "window:\(windowID)", "intent": "Click",
                                                                     "steps": [point(1), point(2), point(0)]] as JSONObject])
            let preview = try sink.nextBlocking()
            let steps = preview["steps"] as? [JSONObject] ?? []
            out["preview_tiers"] = steps.map { $0.string("tier") }
            out["preview_names"] = steps.map { $0.string("name") }

            // The run asks before clicking Delete; denied, nothing is deleted.
            var asked = [JSONObject]()
            let lock = NSLock()
            sink.onEvent = { event in
                guard event.string("kind") == "decision.request" else { return }
                lock.withLock { asked.append(event) }
                executor.receive(["id": "d", "kind": "decide", "plan_id": "p_menu", "step": event["step"] as? Int ?? 0, "decision": "deny"])
            }
            executor.receive(["id": "c", "kind": "run", "plan_id": "p_menu", "approval": "builtin", "trust_mode": "confirm_risky", "ask": [Int](),
                              "plan": ["target": "window:\(windowID)", "intent": "Click", "finish": "none",
                                       "steps": [point(1)]] as JSONObject])
            let run = try sink.nextBlocking()
            sink.onEvent = nil
            out["run_status"] = run.string("status")
            out["run_reason"] = run.string("reason")
            out["run_asked"] = lock.withLock { asked.count }

            // An item pressed by name: the menu answers and closes.
            executor.receive(["id": "c", "kind": "run", "plan_id": "p_copy", "approval": "builtin", "ask": [Int](),
                              "plan": ["target": "window:\(windowID)", "intent": "Copy", "finish": "none",
                                       "steps": [["do": "press", "target": ["role": "menuitem", "name": "Copy"]]]] as JSONObject])
            let pressed = try sink.nextBlocking()
            out["copy_status"] = pressed.string("status")
            out["copy_effects"] = effects(pressed)
            out["copy_reason"] = pressed.string("reason")
        } catch {
            out["error"] = String(describing: error)
        }
        return out
    }

    /// Two real documents with identically named editors. Route only within this host, through
    /// AppKit's current key window, so a bad destination really does edit the other document.
    @MainActor
    private static func documents(_ executor: HandsMacExecutor, _ sink: Sink) async throws -> JSONObject {
        NSApp.activate(ignoringOtherApps: true)
        let size = CGSize(width: 380, height: 180)
        let a = NSTextView(frame: CGRect(origin: .zero, size: size))
        let b = NSTextView(frame: a.frame)
        a.setAccessibilityLabel("Notes")
        b.setAccessibilityLabel("Notes")
        a.string = "alpha"
        b.string = "bravo"
        let first = try await window("Document A", a, size: size)
        defer { dismiss(first) }
        let second = try await window("Document B", b, size: size)
        defer { dismiss(second) }
        let id = CGWindowID(first.windowNumber)
        var eventsA = [String](), eventsB = [String]()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = folder.appendingPathComponent("Sample.txt")
        let copy = folder.appendingPathComponent("Copy.txt")
        var moveOnSave = false, saves = 0
        executor.inputOverride = { event, pid in
            MainActor.assumeIsolated {
                guard pid == getpid(), let window = NSApp.keyWindow,
                      let view = window.firstResponder as? NSTextView, let key = NSEvent(cgEvent: event) else { return }
                let record = "\(event.type.rawValue):\(key.keyCode)"
                if view === a { eventsA.append(record) } else if view === b { eventsB.append(record) }
                if moveOnSave, event.type == .keyUp, key.keyCode == 1 {
                    second.makeKeyAndOrderFront(nil)
                }
                guard event.type == .keyDown else { return }
                if key.modifierFlags.contains(.command), key.keyCode == 1 {
                    saves += 1
                    try? view.string.write(to: key.modifierFlags.contains(.shift) ? copy : saved, atomically: true, encoding: .utf8)
                } else if key.modifierFlags.contains(.command), key.keyCode == 6 {
                    if key.modifierFlags.contains(.shift) { view.undoManager?.redo() } else { view.undoManager?.undo() }
                } else if key.modifierFlags.contains(.command), key.keyCode == 0 { view.selectAll(nil) }
                else if key.keyCode == 51 { view.deleteBackward(nil) }
                else { view.keyDown(with: key) }
            }
        }
        defer { executor.inputOverride = nil }
        func front(_ window: NSWindow, _ view: NSTextView) async throws {
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(view)
            try await waitFor { window.isKeyWindow && window.firstResponder === view }
            view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        }
        func run(_ name: String, _ steps: [JSONObject]) async throws -> JSONObject {
            executor.receive(command(window: id, plan: name, steps))
            return try await sink.next()
        }
        let keys: [JSONObject] = [["do": "key", "key": "Meta+a"], ["do": "key", "key": "Backspace"]]
        var out: JSONObject = [:]
        try await front(first, a)
        try await front(second, b)
        let initial = b.selectedRange()
        var results = [String]()
        for i in 0..<3 {
            let result = try await run("behind\(i)", [["do": "type", "text": "x"]])
            results.append(result.string("reason"))
            out["detail"] = result.string("context")
        }
        let blocked = try await run("behind_keys", keys)
        results.append(blocked.string("reason"))
        out["behind"] = results
        out["a_before"] = a.string
        out["b_before"] = b.string
        out["b_initial"] = NSStringFromRange(initial)
        out["b_after"] = NSStringFromRange(b.selectedRange())
        out["b_events"] = eventsB
        out["a_unexpected"] = eventsA
        try await front(first, a)
        let typed = try await run("named", [["do": "type", "target": target("textbox", "Notes"), "text": "!"]])
        out["named"] = typed.string("status")
        out["a_typed"] = a.string
        out["typed_scope"] = firstStep(typed).string("verification")
        let edited = try await run("keys", keys)
        out["keys"] = edited.string("status")
        out["select_evidence"] = firstStep(edited).string("evidence")
        out["a_events"] = eventsA
        out["a_final"] = a.string
        out["a_selection"] = NSStringFromRange(a.selectedRange())
        out["b_final"] = b.string
        out["ids"] = [Int(id), second.windowNumber]
        a.allowsUndo = true
        a.undoManager?.removeAllActions()
        a.string = "Sample"
        try await front(first, a)
        let saveKey: JSONObject = ["do": "key", "key": "Meta+S"]
        let saving = try await run("save_upper", [saveKey])
        out["save_status"] = saving.string("status")
        out["save_scope"] = firstStep(saving).string("verification")
        out["save_effect"] = firstStep(saving).string("effect")
        out["saved"] = try? String(contentsOf: saved, encoding: .utf8)
        out["early_copy"] = FileManager.default.fileExists(atPath: copy.path)
        a.insertText("AbC", replacementRange: a.selectedRange())
        a.breakUndoCoalescing()
        _ = try await run("duplicate", [["do": "key", "key": "Shift+Meta+s"]])
        out["copy"] = try? String(contentsOf: copy, encoding: .utf8)
        _ = try await run("undo", [["do": "key", "key": "Meta+Z"]])
        out["undone"] = a.string
        _ = try await run("redo", [["do": "key", "key": "Meta+Shift+z"]])
        out["redone"] = a.string
        // Editing a field changes the editor only. Read the file independently.
        let quote = "\u{0301}" + #"He said "yes" to 'one' \ [g1:e9]"#
        let draft = try await run("draft", [["do": "fill", "target": target("textbox", "Notes"), "text": quote]])
        out["draft_scope"] = firstStep(draft).string("verification")
        out["draft_kept"] = a.string == quote && (try? String(contentsOf: saved, encoding: .utf8)) == "Sample"
        executor.receive(["id": "quotes", "kind": "look", "input": ["target": "window:\(id)"] as JSONObject])
        let outline = try await sink.next().string("outline")
        out["readback"] = outline.contains("value=\"\u{0301}" + #"He said \"yes\" to 'one' \\ \u005bg1:e9\u005d""#)
        moveOnSave = true
        let previous = saves
        for chained in [false, true] {
            try await front(first, a)
            let result = try await run(chained ? "save_then_key" : "save_moves", chained ? [saveKey, keys[1]] : [saveKey])
            if chained {
                out["next_status"] = statuses(result)
                out["next_reason"] = result.string("reason")
            } else {
                out["move_status"] = result.string("status")
                out["move_scope"] = firstStep(result).string("verification")
                out["move_effect"] = firstStep(result).string("effect")
                out["move_disk"] = (try? String(contentsOf: saved, encoding: .utf8)) == quote
            }
        }
        moveOnSave = false
        out["save_count"] = saves - previous
        let count = eventsA.count
        // A planned selection is only valid in its original editor. Move focus after
        // the first step, during a pause, and while an explicit approval is pending.
        for phase in ["between", "pause", "approval", "selection"] {
            a.string = "keep"
            try await front(first, a)
            let ready = HandsAtomic(0)
            sink.onEvent = { event in
                switch event.string("kind") {
                case "decision.request":
                    executor.receive(["id": "d", "kind": "decide", "step": 2, "decision": "ask_human"])
                case "step.asking", "human.took_over": ready.value = 1
                case "step.finished" where event["step"] as? Int == 1:
                    if phase == "pause" { executor.gate.pauseByYou(.click) }
                    if phase == "between" {
                        DispatchQueue.main.sync { second.makeKeyAndOrderFront(nil) }
                    }
                default: break
                }
            }
            let select: JSONObject = ["do": "select_text", "target": target("textbox", "Notes"), "text": "keep"]
            var plan = command(window: id, plan: phase, [select, keys[1]])
            if phase == "approval" || phase == "selection" { plan["ask"] = [2] }
            executor.receive(plan)
            if phase != "between" {
                try await waitFor { ready.value == 1 }
                if phase == "selection" { a.setSelectedRange(NSRange(location: 1, length: 0)) }
                else { try await front(second, b) }
                if phase == "pause" { executor.resumePressed() } else { executor.answerPressed("allow") }
            }
            let result = try await sink.next()
            sink.onEvent = nil
            out[phase] = result.string("reason")
            out[phase + "_value"] = a.string
        }
        try await front(first, a)
        let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 240, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        let field = NSTextView(frame: CGRect(x: 0, y: 0, width: 240, height: 100))
        field.setAccessibilityLabel("Notes")
        field.string = "sheet"
        sheet.contentView = field
        first.beginSheet(sheet, completionHandler: nil)
        try await waitFor { sheet.isVisible }
        sheet.makeFirstResponder(field)
        let sheetResult = try await run("sheet", [["do": "type", "text": "x"]])
        out["sheet"] = sheetResult.string("reason")
        out["sheet_value"] = field.string
        first.endSheet(sheet)
        out["a_extra"] = eventsA.count - count
        out["b_extra"] = eventsB
        // Return reached the list, but the rename editor has not appeared yet.
        let list = NSTableView(frame: a.frame)
        list.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("Items")))
        list.allowsMultipleSelection = true
        let rows = EmptyRows()
        list.dataSource = rows
        list.delegate = rows
        list.reloadData()
        list.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let files = try await window("Delayed rename", list, size: size)
        defer { dismiss(files); withExtendedLifetime(rows) {} }
        files.makeFirstResponder(list)
        try await waitFor { files.isKeyWindow && files.firstResponder === list }
        var listKeys = [Int]()
        executor.inputOverride = { event, _ in
            MainActor.assumeIsolated {
                guard event.type == .keyDown, let key = NSEvent(cgEvent: event) else { return }
                listKeys.append(Int(key.keyCode))
                if key.modifierFlags.contains(.command), key.keyCode == 0 { list.selectAll(nil) }
            }
        }
        executor.receive(command(window: CGWindowID(files.windowNumber), plan: "rename", [
            ["do": "key", "key": "Enter"], ["do": "wait", "ms": 50], keys[0]
        ]))
        let rename = try await sink.next()
        out["rename"] = rename.string("reason")
        out["list_keys"] = listKeys
        out["list_kept"] = list.selectedRowIndexes == IndexSet(integer: 1)
        out["b_kept"] = b.string == "bravo" && b.selectedRange() == initial
        return out
    }

    /// A real scroll view with a virtualized accessibility list. A row and its
    /// passive label describe one item. The inline editor has its own identity.
    @MainActor
    private static func listNavigation(_ executor: HandsMacExecutor, _ sink: Sink) async throws -> JSONObject {
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 340, height: 220))
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .legacy
        let list = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 1800))
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.table)
        list.setAccessibilityLabel("Sidebar")
        var rows = [NSView]()
        for i in 1...60 {
            let row = NSView(frame: CGRect(x: 0, y: (60 - i) * 30, width: 300, height: 30))
            row.setAccessibilityElement(true)
            row.setAccessibilityRole(.row)
            row.setAccessibilitySelected(i == 2)
            let label = NSTextField(labelWithString: i == 2 ? "Appearance" : i == 55 ? "Draft.txt" : "Item \(i).txt")
            label.frame = CGRect(x: 8, y: 5, width: 230, height: 20)
            row.addSubview(label)
            row.setAccessibilityChildren([label])
            list.addSubview(row)
            rows.append(row)
        }
        list.setAccessibilityRows(rows)
        list.setAccessibilityChildren(rows)
        list.setAccessibilitySelectedRows([rows[1]])
        scroll.documentView = list
        let host = try await window("List navigation", scroll, size: scroll.frame.size)
        defer { dismiss(host) }
        let id = CGWindowID(host.windowNumber)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: list.frame.height - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        let draft = rows[54]
        var out = JSONObject()
        func visible() -> Bool { scroll.documentVisibleRect.contains(CGPoint(x: draft.frame.midX, y: draft.frame.midY)) }
        func look(_ find: String? = nil) async throws -> String {
            var input: JSONObject = ["target": "window:\(id)"]
            if let find { input["find"] = find }
            executor.receive(["id": "items", "kind": "look", "input": input])
            return try await sink.next().string("outline")
        }
        let first = try await look()
        out["first"] = String(first.prefix(380))
        out["selected"] = first.split(separator: "\n").contains { $0.contains("row \"Appearance\"") && $0.contains(" selected") }
        let found = try await look("Draft.txt")
        out["found"] = found
        if out["selected"] as? Bool != true || !found.contains("row \"Draft.txt\"") {
            let app = AXUIElementCreateApplication(getpid())
            if let windows = HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement],
               let root = windows.first(where: { HandsAX.windowID($0) == id }) {
                var roles = [String]()
                HandsAX.walk(root, maxNodes: 14) { node, depth, _ in
                    roles.append("\(depth) \(node.axRole) children=\(node.children.count) named=\(!node.name.isEmpty) focused=\(node.focused)")
                    return true
                }
                out["roles"] = roles.joined(separator: " | ")
            }
        }
        out["before"] = visible()
        executor.receive(command(window: id, plan: "missing", [
            ["do": "scroll", "target": ["role": "row", "name": "Item 55.txt", "match": "exact"]],
        ]))
        let missing = try await sink.next()
        out["missing"] = missing.string("reason")
        let near = firstStep(missing)["near"] as? [JSONObject] ?? []
        out["near"] = near.map { $0.string("name") }
        executor.receive(command(window: id, plan: "reveal", [
            ["do": "scroll", "target": ["text": "Draft.txt", "match": "exact"]],
        ]))
        let reveal = try await sink.next()
        out["reason"] = reveal.string("reason")
        out["evidence"] = firstStep(reveal).string("evidence")
        out["after"] = visible()
        guard visible() else { return out }

        let field = NSTextField(string: "Draft.txt")
        field.frame = CGRect(x: 8, y: 3, width: 230, height: 24)
        field.setAccessibilityLabel("Rename")
        draft.subviews.forEach { $0.removeFromSuperview() }
        draft.addSubview(field)
        draft.setAccessibilityChildren([field])
        host.makeFirstResponder(field)
        try await waitFor { field.currentEditor() != nil }
        let editing = try await look("Draft.txt")
        out["editing"] = editing
        var keys = [Int]()
        executor.inputOverride = { event, pid in
            MainActor.assumeIsolated {
                guard pid == getpid(), event.type == .keyDown,
                      let editor = field.currentEditor(), host.firstResponder === editor,
                      let key = NSEvent(cgEvent: event) else { return }
                keys.append(Int(key.keyCode))
                if key.keyCode == 0, key.modifierFlags.contains(.command) { editor.selectAll(nil) }
                else if key.keyCode == 53 { _ = field.abortEditing() }
                else { editor.keyDown(with: key) }
            }
        }
        defer { executor.inputOverride = nil }
        executor.receive(command(window: id, plan: "edit", [
            ["do": "key", "key": "Meta+a"], ["do": "type", "text": "Updated.txt"],
        ]))
        let edit = try await sink.next()
        out["edit"] = edit.string("status")
        out["edit_effects"] = effects(edit)
        out["edit_reason"] = edit.string("reason")
        out["editor_value"] = field.currentEditor()?.string
        executor.receive(command(window: id, plan: "cancel", [["do": "key", "key": "Escape"]]))
        out["escape"] = try await sink.next().string("status")
        out["keys"] = keys
        out["closed"] = field.currentEditor() == nil
        return out
    }

    private final class Readout: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    @MainActor
    private static func controls(_ lab: HandsLab, _ executor: HandsMacExecutor, _ sink: Sink) async throws -> JSONObject {
        var out = JSONObject()
        let long = String(repeating: "x", count: 739)
        executor.receive(command(lab, [["do": "fill", "target": target("textbox", "Name"), "text": long]]))
        let fill = try await sink.next()
        out["long"] = fill.string("status") == "done" && lab.name.stringValue == long
        let display = Readout(frame: CGRect(x: 0, y: 0, width: 350, height: 150))
        display.setAccessibilityElement(true)
        display.setAccessibilityRole(.staticText)
        display.setAccessibilityLabel("Display")
        display.setAccessibilityValue("")
        let panel = NSView(frame: display.frame)
        panel.addSubview(display)
        let host = try await window("Display", panel, size: panel.frame.size)
        defer { dismiss(host) }
        host.makeFirstResponder(display)
        let id = CGWindowID(host.windowNumber)
        var received = "", packets = [String]()
        var drop = false
        executor.inputOverride = { event, _ in
            guard event.type == .keyDown else { return }
            MainActor.assumeIsolated {
                var chars = [UniChar](repeating: 0, count: 64), length = 0
                event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
                let packet = String(decoding: chars.prefix(length), as: UTF16.self)
                packets.append(packet)
                if let first = packet.first, !drop || first != "3" { received.append(first) }
                display.setAccessibilityValue(received)
            }
        }
        defer { executor.inputOverride = nil; sink.onEvent = nil }
        for pass in 0...1 {
            drop = pass == 1
            received = ""
            display.setAccessibilityValue(received)
            packets = []
            executor.receive(command(window: id, plan: "digits\(pass)", [["do": "type", "text": "1234👩‍💻"]]))
            let result = try await sink.next()
            out["received\(pass)"] = received
            out["packets\(pass)"] = packets
            out["status\(pass)"] = result.string("status")
            out["reason\(pass)"] = result.string("reason")
        }

        let bar = NSApp.mainMenu ?? NSMenu()
        NSApp.mainMenu = bar
        if bar.items.isEmpty { bar.addItem(withTitle: "Lab", action: nil, keyEquivalent: "").submenu = NSMenu() }
        let root = bar.addItem(withTitle: "Format", action: nil, keyEquivalent: "")
        let format = NSMenu(title: "Format")
        format.autoenablesItems = false
        root.submenu = format
        let counter = MenuCounter()
        let choice = format.addItem(withTitle: "Mark Sample", action: #selector(MenuCounter.copyItem), keyEquivalent: "")
        choice.target = counter
        defer { bar.removeItem(root) }
        let menuStep: JSONObject = ["do": "menu", "path": ["Format", "Mark Sample"]]
        executor.receive(["id": "inspect", "kind": "look", "input": ["target": "window:\(id)", "menu_path": ["Format"]] as JSONObject])
        out["discover"] = try await sink.next().string("outline").contains("Mark Sample")
        executor.receive(["id": "menu_preview", "kind": "preview", "trust_mode": "strict", "plan": ["target": "window:\(id)", "steps": [menuStep]] as JSONObject])
        let preview = try await sink.next()
        out["tier"] = (preview["steps"] as? [JSONObject])?.first?.string("tier")
        out["preview_count"] = counter.copies
        // This app is not TextEdit. Even an identical menu path must still ask in strict mode.
        let imitation = format.addItem(withTitle: "Wrap to Page", action: choice.action, keyEquivalent: "")
        imitation.target = counter
        let wrap: JSONObject = ["do": "menu", "path": ["Format", imitation.title]]
        executor.receive(["id": "preview_wrap", "kind": "preview", "trust_mode": "strict", "plan": ["target": "window:\(id)", "steps": [wrap]] as JSONObject])
        out["untrusted_wrap"] = (try await sink.next()["steps"] as? [JSONObject])?.first?.string("tier")
        format.removeItem(imitation)
        sink.onEvent = { event in
            if event.string("kind") == "decision.request" {
                executor.receive(["kind": "decide", "step": 1, "decision": "ask_human"])
            } else if event.string("kind") == "step.asking" {
                executor.answerPressed("skip")
            }
        }
        for (action, key) in [("quit", "Meta+q"), ("logout", "Meta+Shift+q")] {
            var question = command(window: id, plan: action, [["do": "key", "key": HandsRules.chord(key)]])
            question["ask"] = [1]
            executor.receive(question)
            let result = try await sink.next()
            out[action + "_result"] = result.string("status")
            out[action + "_step"] = firstStep(result).string("status")
            out[action + "_reason"] = firstStep(result).string("reason")
            out[action + "_why"] = sink.lastQuestion.string("why")
            out[action + "_what"] = sink.lastQuestion.string("what")
        }
        sink.onEvent = nil
        choice.isEnabled = false
        executor.receive(command(window: id, plan: "disabled", [menuStep]))
        out["disabled"] = try await sink.next().string("reason")
        choice.isEnabled = true
        let duplicate = format.addItem(withTitle: choice.title, action: choice.action, keyEquivalent: "")
        duplicate.target = counter
        executor.receive(command(window: id, plan: "duplicate", [menuStep]))
        out["duplicate"] = try await sink.next().string("reason")
        format.removeItem(duplicate)
        for phase in ["skip", "allow", "changed"] {
            let asking = HandsAtomic(0)
            sink.onEvent = { event in
                if event.string("kind") == "decision.request" {
                    executor.receive(["id": "d", "kind": "decide", "step": 1, "decision": "ask_human"])
                }
                if event.string("kind") == "step.asking" { asking.value = 1 }
            }
            var plan = command(window: id, plan: "menu_\(phase)", [menuStep])
            plan["ask"] = [1]
            executor.receive(plan)
            try await waitFor(1) { asking.value == 1 }
            if phase == "changed" { choice.title = "New Command" }
            executor.answerPressed(phase == "skip" ? "skip" : "allow")
            let result = try await sink.next()
            out[phase] = result.string("reason")
            out[phase + "_count"] = counter.copies
            out[phase + "_asked"] = asking.value
            sink.onEvent = nil
        }
        // An unreachable button with a real AX frame outside its window. A second
        // visible button proves a named scroll can succeed without moving anything.
        let item = NSButton(title: "Last item", target: nil, action: nil)
        item.frame = CGRect(x: 12, y: 600, width: 130, height: 32)
        panel.addSubview(item)
        let scroll: JSONObject = ["do": "scroll", "target": target("button", "Last item")]
        for here in [false, true] {
            if here { item.setFrameOrigin(CGPoint(x: 12, y: 30)) }
            let press: JSONObject = ["do": "press", "target": target("button", "Last item")]
            executor.receive(command(window: id, plan: "row\(here)", here ? [scroll] : [scroll, press]))
            let result = try await sink.next()
            let steps = result["steps"] as? [JSONObject]
            if here { out["evidence"] = steps?.first?.string("evidence") }
            else { out["following"] = steps?.last?.string("status") }
            out[here ? "visible" : "outside"] = here ? result.string("status") : result.string("reason")
        }
        return out
    }

    // MARK: Safety and data integrity

    /// A web view for the safety-fill page, made by the lab host (which links WebKit; FoveoKit does not).
    @MainActor package static var makeWebView: ((String) -> NSView)?

    private nonisolated static func command(window: CGWindowID, plan id: String, _ steps: [JSONObject]) -> JSONObject {
        ["id": "c_\(id)", "kind": "run", "plan_id": id, "approval": "builtin", "trust_mode": "confirm_risky", "ask": [Int](),
         "plan": ["target": "window:\(window)", "intent": "Safety check", "finish": "none", "steps": steps] as JSONObject]
    }

    /// A plain window of this process that Hands may drive, shown and drivable.
    @MainActor
    private static func window(_ title: String, _ content: NSView, size: CGSize) async throws -> NSWindow {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.center()
        window.makeKeyAndOrderFront(nil)
        let id = CGWindowID(window.windowNumber)
        HandsGuard.allowOwn(id, true)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if HandsWindows.list().contains(where: { $0.id == id }), HandsWindows.element(for: id, pid: getpid()) != nil { return window }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Timeout()
    }

    @MainActor
    private static func dismiss(_ window: NSWindow) {
        HandsGuard.allowOwn(CGWindowID(window.windowNumber), false)
        window.orderOut(nil)
    }

    private static func firstStep(_ result: JSONObject) -> JSONObject { (result["steps"] as? [JSONObject])?.first ?? [:] }

    /// A fill is ok only when the field reads back what was asked. A page whose script throws the text away is
    /// fill_unverified, and the plan stops there.
    @MainActor
    private static func safetyFill(_ lab: HandsLab, _ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        var out = [String: Any]()
        // A native field: set, read back, and the evidence says what changed.
        executor.receive(command(lab, [["do": "fill", "target": target("textbox", "Name"), "text": "Grace Hopper"]]))
        let native = try await sink.next()
        out["native_status"] = native.string("status")
        out["native_effect"] = firstStep(native).string("effect")
        out["native_evidence"] = firstStep(native).string("evidence")
        out["native_name"] = lab.name.stringValue
        guard let make = makeWebView else {
            out["web_error"] = "no web view"
            return out
        }
        let page = """
        <!doctype html><html><body><label>Title <input id="t" aria-label="Title"></label>
        <script>
        const t = document.getElementById('t');
        // The page throws away whatever reaches the field, the way some sites' scripts reset one.
        t.addEventListener('input', () => { t.value = ''; });
        setInterval(() => { if (t.value) t.value = ''; }, 10);
        </script></body></html>
        """
        let web = try await window("Web form", make(page), size: CGSize(width: 420, height: 200))
        defer { dismiss(web) }
        let id = CGWindowID(web.windowNumber)
        // Keys Foveo types reach this process's own key window, and nothing else.
        executor.inputOverride = { event, _ in
            if event.type == .keyDown || event.type == .keyUp { event.postToPid(getpid()) }
        }
        defer { executor.inputOverride = nil }
        var found = false
        let deadline = Date().addingTimeInterval(10)
        while !found, Date() < deadline {
            executor.receive(["id": "l", "kind": "look", "input": ["target": "window:\(id)"] as JSONObject])
            found = try await sink.next().string("outline").contains("textbox \"Title\"")
            if !found { try await Task.sleep(nanoseconds: 200_000_000) }
        }
        out["web_found"] = found
        executor.receive(command(window: id, plan: "p_web", [
            ["do": "fill", "target": target("textbox", "Title"), "text": "Quarterly report"],
            ["do": "wait", "ms": 1],
        ]))
        let run = try await sink.next()
        out["web_status"] = run.string("status")
        out["web_reason"] = run.string("reason")
        out["web_steps"] = statuses(run)
        out["web_step_reason"] = firstStep(run).string("reason")
        return out
    }

    /// A menu button that opens its menu after the press returns, as a real one does, so an Accessibility
    /// press never waits on the menu's tracking loop.
    final class LabMenuButton: NSButton {
        var popUpMenu: NSMenu?
        /// Presses that reached the button, and menus it opened, for the lab's report.
        var presses = 0
        var opened = 0
        /// What each opening did, for the lab's report.
        var notes = [String]()
        /// The view the menu opens in, as the audit lab's does: the window's content.
        weak var host: NSView?
        weak var otherOpener: LabMenuButton?
        private var pending = false
        override func accessibilityRole() -> NSAccessibility.Role? { .menuButton }
        override func accessibilityPerformPress() -> Bool {
            openWhenFree()
            return true
        }
        /// A press that arrives as a click (Accessibility's press on a button can) opens the menu too.
        @objc func clicked() { openWhenFree() }

        /// A menu of this process tracks on the main thread; opened inside Foveo's own work there (a step's
        /// settle pumps the run loop) it would hold that step until it closed. Opens once that work returned.
        private func openWhenFree() {
            presses += 1
            if let otherOpener { otherOpener.clicked(); return }
            guard !pending else { return }
            pending = true
            scheduleOpen()
        }

        private func scheduleOpen() {
            DispatchQueue.main.async { [weak self] in
                guard let self, let menu = self.popUpMenu else { return }
                if HandsMacExecutor.ownerDepth.value > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self] in self?.scheduleOpen() }
                    return
                }
                // A second press while the popup is tracking cannot open a
                // second instance of that same menu.
                defer { self.pending = false }
                self.opened += 1
                let host = self.host ?? self
                let corner = host === self ? CGPoint(x: 0, y: self.bounds.height + 2) : CGPoint(x: self.frame.minX, y: self.frame.minY - 2)
                let started = Date()
                self.notes.append("open active=\(NSApp.isActive) key=\(self.window?.isKeyWindow ?? false)")
                let chosen = menu.popUp(positioning: nil, at: corner, in: host)
                self.notes.append(String(format: "closed chosen=%@ after %.2fs", chosen ? "yes" : "no", Date().timeIntervalSince(started)))
            }
        }
    }

    /// A menu over a window with a fully transparent sibling window in front (the helper layer Freeform keeps):
    /// opening a menu and choosing Delete asks once, before the menu opens; a click on an open menu's Delete
    /// closes the menu to ask and, on Allow, opens it again and presses Delete by name; a Delete that changed
    /// while Foveo asked stops the step with target_changed.
    @MainActor
    private static func safetyMenu(_ lab: HandsLab, _ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        let counter = MenuCounter()
        let menu = NSMenu(title: "Actions")
        let copy = NSMenuItem(title: "Copy", action: #selector(MenuCounter.copyItem), keyEquivalent: "")
        let delete = NSMenuItem(title: "Delete", action: #selector(MenuCounter.deleteItem), keyEquivalent: "")
        for item in [copy, delete] { item.target = counter; menu.addItem(item) }
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 460, height: 320))
        let button = LabMenuButton(title: "Actions", target: nil, action: nil)
        button.popUpMenu = menu
        button.target = button
        button.action = #selector(LabMenuButton.clicked)
        button.host = content
        button.setAccessibilityLabel("Actions")
        button.frame = CGRect(x: 20, y: 260, width: 120, height: 32)
        content.addSubview(button)
        // The requested control does nothing while a different button opens
        // its own real menu elsewhere on the same board.
        let unrelated = LabMenuButton(title: "Separate", target: nil, action: nil)
        unrelated.setAccessibilityLabel("Separate")
        unrelated.target = unrelated
        unrelated.action = #selector(LabMenuButton.clicked)
        unrelated.frame = CGRect(x: 305, y: 30, width: 120, height: 32)
        unrelated.otherOpener = button
        content.addSubview(unrelated)
        let board = try await window("Board", content, size: content.frame.size)
        defer { dismiss(board) }
        // The transparent helper layer, in front of the board and wider than it, at the normal window layer.
        let helper = NSWindow(contentRect: board.frame.insetBy(dx: -120, dy: -120), styleMask: .borderless, backing: .buffered, defer: false)
        helper.isReleasedWhenClosed = false
        helper.alphaValue = 0
        helper.ignoresMouseEvents = true
        helper.order(.above, relativeTo: board.windowNumber)
        defer { helper.orderOut(nil) }
        // No pointer input leaves the lab.
        executor.inputOverride = { _, _ in }
        defer { executor.inputOverride = nil }
        let boardID = CGWindowID(board.windowNumber)
        let box = MenuBox()
        let worker = Thread {
            box.out = safetyMenuChecks(board: boardID, executor: executor, sink: sink, menu: menu, delete: delete, counter: counter)
            HandsMacExecutor.onOwner(getpid()) {
                box.out["button_presses"] = button.presses
                box.out["button_opened"] = button.opened
                box.out["button_notes"] = button.notes
            }
            HandsMacExecutor.onOwner(getpid()) { menu.cancelTracking() }
            box.done.signal()
        }
        worker.start()
        while box.done.wait(timeout: .now()) == .timedOut { try await Task.sleep(nanoseconds: 50_000_000) }
        var out = box.out
        out["helper_alpha_zero"] = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID))
            .contains { ($0[kCGWindowNumber as String] as? Int) == helper.windowNumber && ($0[kCGWindowAlpha as String] as? Double) == 0 }
        return out
    }

    /// Runs on a plain thread: the menu's tracking loop holds the main thread while it is open.
    private nonisolated static func safetyMenuChecks(board: CGWindowID, executor: HandsMacExecutor, sink: Sink, menu: NSMenu,
                                                     delete: NSMenuItem, counter: MenuCounter) -> [String: Any] {
        var out = [String: Any]()
        let lock = NSLock()
        var asked = [JSONObject]()
        var rename: String?
        // Every question goes to the pill, and the pill says Allow, as a person would.
        sink.onEvent = { event in
            switch event.string("kind") {
            case "decision.request":
                executor.receive(["id": "d", "kind": "decide", "plan_id": event.string("plan_id"), "step": event["step"] as? Int ?? 0,
                                  "decision": "ask_human"])
            case "step.asking":
                lock.withLock { asked.append(event) }
                if let title = lock.withLock({ rename }) { HandsMacExecutor.onOwner(getpid()) { delete.title = title } }
                executor.answerPressed("allow")
            default: break
            }
        }
        defer { sink.onEvent = nil }
        let deletes = { HandsMacExecutor.onOwner(getpid()) { counter.deletes } }
        // A menu sends its item's action a moment after it closes: the count once it has held still.
        let settled = { () -> Int in
            var last = deletes(), still = Date()
            let end = Date().addingTimeInterval(3)
            while Date() < end {
                Thread.sleep(forTimeInterval: 0.05)
                let now = deletes()
                if now != last { (last, still) = (now, Date()) } else if Date().timeIntervalSince(still) >= 0.6 { break }
            }
            return last
        }
        let opener: JSONObject = ["do": "press", "target": ["role": "button", "name": "Actions"]]
        do {
            let separate: JSONObject = ["do": "press", "target": ["role": "button", "name": "Separate"]]
            executor.receive(command(window: board, plan: "p_separate", [separate]))
            let unrelated = try sink.nextBlocking()
            out["separate_status"] = unrelated.string("status")
            out["separate_effects"] = effects(unrelated)
            let previous = HandsMacExecutor.onOwner(getpid()) { HandsAX.openMenus(pid: getpid()).first }
            out["separate_menu"] = previous != nil
            // The same menu is already at Actions, exactly where a new one
            // would appear. Its continued presence cannot confirm the press.
            executor.receive(command(window: board, plan: "p_existing", [opener]))
            let existing = try sink.nextBlocking()
            out["existing_status"] = existing.string("status")
            out["existing_effects"] = effects(existing)
            out["existing_menu"] = HandsMacExecutor.onOwner(getpid()) {
                defer { menu.cancelTracking() }
                guard let previous else { return false }
                return HandsAX.openMenus(pid: getpid()).contains { CFEqual($0, previous) }
            }
            Thread.sleep(forTimeInterval: 0.3)
            // 1. Open the menu and choose Delete: one question, at the opener, then Delete without another.
            executor.receive(command(window: board, plan: "p_choose", [opener, ["do": "press", "target": ["role": "menuitem", "name": "Delete"]]]))
            let chosen = try sink.nextBlocking()
            out["choose_status"] = chosen.string("status")
            out["choose_effects"] = effects(chosen)
            out["choose_evidence"] = (chosen["steps"] as? [JSONObject] ?? []).map { $0.string("evidence") }
            out["choose_reason"] = chosen.string("reason")
            out["choose_steps"] = statuses(chosen)
            out["choose_asked"] = lock.withLock { asked.count }
            out["choose_what"] = lock.withLock { asked.first?.string("what") ?? "" }
            out["choose_deletes"] = settled()
            out["choose_results"] = (chosen["steps"] as? [JSONObject] ?? []).map { "\($0.string("status")) \($0.string("effect")) \(($0["hit"] as? JSONObject)?.string("name") ?? "")" }
            out["choose_events"] = sink.kinds

            // Where the open menu's items are, from a plan that only opens it.
            executor.receive(command(window: board, plan: "p_open", [opener]))
            let opened = try sink.nextBlocking()
            out["open_status"] = opened.string("status")
            out["open_evidence"] = (opened["steps"] as? [JSONObject])?.first?.string("evidence") ?? ""
            var items = [(name: String, frame: CGRect)]()
            let deadline = Date().addingTimeInterval(3)
            while items.isEmpty, Date() < deadline {
                items = HandsMacExecutor.onOwner(getpid()) {
                    HandsAX.openMenus(pid: getpid()).flatMap { open in
                        (HandsAX.attribute(open, kAXChildrenAttribute) as? [AXUIElement] ?? []).compactMap { item -> (String, CGRect)? in
                            guard let node = HandsAX.node(item), node.axRole == "AXMenuItem", let frame = node.frame else { return nil }
                            return (node.name, frame)
                        }
                    }
                }
                if items.isEmpty { Thread.sleep(forTimeInterval: 0.05) }
            }
            out["menu_items"] = items.map(\.name)
            guard let window = HandsWindows.list().first(where: { $0.id == board })?.bounds,
                  let item = items.first(where: { $0.name == "Delete" })?.frame else {
                out["error"] = "menu did not open"
                return out
            }
            out["hit_role"] = HandsMacExecutor.onOwner(getpid()) {
                (HandsAX.hit(at: CGPoint(x: item.midX, y: item.midY)) ?? HandsAX.hit(at: CGPoint(x: item.midX, y: item.midY), in: getpid()))
                    .flatMap { HandsAX.node($0)?.axRole } ?? ""
            }
            HandsMacExecutor.onOwner(getpid()) { menu.cancelTracking() }
            Thread.sleep(forTimeInterval: 0.3)
            let click: JSONObject = ["do": "click_at", "x": Double(item.midX - window.minX), "y": Double(item.midY - window.minY), "space": "window"]

            // 2. A click on the open menu's Delete: Foveo closes the menu to ask, and on Allow opens it again and
            // presses Delete by name.
            lock.withLock { asked.removeAll() }
            let before = settled()
            executor.receive(command(window: board, plan: "p_reopen", [opener, click]))
            let reopened = try sink.nextBlocking()
            out["reopen_status"] = reopened.string("status")
            out["reopen_effects"] = effects(reopened)
            out["reopen_reason"] = reopened.string("reason")
            out["reopen_steps"] = statuses(reopened)
            out["reopen_why"] = lock.withLock { asked.first?.string("why") ?? "" }
            out["reopen_hit"] = ((reopened["steps"] as? [JSONObject])?.last?["hit"] as? JSONObject)?.string("name") ?? ""
            out["reopen_deletes"] = settled() - before

            // 3. The same, but Delete is renamed while Foveo asks: nothing is pressed, and the step says why.
            lock.withLock { asked.removeAll(); rename = "Delete Everything" }
            let beforeChanged = settled()
            executor.receive(command(window: board, plan: "p_changed", [opener, click]))
            let changed = try sink.nextBlocking()
            out["changed_status"] = changed.string("status")
            out["changed_reason"] = changed.string("reason")
            out["changed_steps"] = statuses(changed)
            out["changed_step_reason"] = ((changed["steps"] as? [JSONObject])?.last ?? [:]).string("reason")
            out["changed_deletes"] = settled() - beforeChanged
            lock.withLock { rename = nil }
        } catch {
            out["error"] = String(describing: error)
            // Where it stalled: the events the plan got to.
            out["events"] = sink.kinds
        }
        return out
    }

    /// Keys never type over a selection the plan did not make; a stroke on a canvas that changes nothing
    /// readable is sent, never confirmed; a click_at says what it hit.
    @MainActor
    private static func safetyKeys(_ lab: HandsLab, _ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        var out = [String: Any]()
        // A click_at on Save in the sample, before anything covers it: the result names what was under the point.
        let frame = lab.window.frame
        let save = lab.window.convertToScreen(lab.save.convert(lab.save.bounds, to: nil))
        executor.inputOverride = { _, _ in }
        executor.receive(command(lab, [["do": "click_at", "x": Double(save.midX - frame.minX), "y": Double(frame.maxY - save.midY), "space": "window"]]))
        let clicked = try await sink.next()
        out["click_status"] = clicked.string("status")
        out["click_effect"] = firstStep(clicked).string("effect")
        let hit = firstStep(clicked)["hit"] as? JSONObject ?? [:]
        out["click_hit_role"] = hit.string("role")
        out["click_hit_name"] = hit.string("name")
        out["click_hit_ref"] = hit.string("ref")
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = CGRect(x: 0, y: 120, width: 460, height: 200)
        let text = try require_(scroll.documentView as? NSTextView)
        text.string = "Heading\nBody text that stays."
        text.setAccessibilityLabel("Notes")
        let canvas = NSView(frame: CGRect(x: 0, y: 0, width: 460, height: 120))
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 460, height: 320))
        content.addSubview(scroll)
        content.addSubview(canvas)
        let notes = try await window("Notes", content, size: content.frame.size)
        defer { dismiss(notes) }
        notes.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location: 0, length: 7))
        executor.inputOverride = { _, _ in }
        defer { executor.inputOverride = nil }
        let id = CGWindowID(notes.windowNumber)

        // Enter with "Heading" selected by someone else: not pressed.
        executor.receive(command(window: id, plan: "p_keys", [["do": "key", "key": "Enter", "target": target("textbox", "Notes")]]))
        let keyed = try await sink.next()
        out["key_status"] = keyed.string("status")
        out["key_reason"] = keyed.string("reason")
        out["key_step_reason"] = firstStep(keyed).string("reason")
        out["text_kept"] = text.string == "Heading\nBody text that stays."

        // A stroke across the canvas: input went out (here, to nowhere) and nothing readable changed.
        executor.receive(command(window: id, plan: "p_stroke", [["do": "stroke", "points": [[0.2, 0.75], [0.5, 0.9], [0.8, 0.75]]]]))
        let stroke = try await sink.next()
        out["stroke_status"] = stroke.string("status")
        out["stroke_effect"] = firstStep(stroke).string("effect")
        out["stroke_evidence"] = firstStep(stroke)["evidence"] != nil

        return out
    }

    // MARK: Session bar and tidy desktop

    /// A window of this process Hands may drive, that can be minimized.
    @MainActor
    private static func agentWindow(_ title: String, at offset: CGFloat) async throws -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 220), styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: CGRect(x: 0, y: 0, width: 360, height: 220))
        window.center()
        window.setFrameOrigin(CGPoint(x: window.frame.minX + offset, y: window.frame.minY - offset))
        window.makeKeyAndOrderFront(nil)
        let id = CGWindowID(window.windowNumber)
        HandsGuard.allowOwn(id, true)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if HandsWindows.list().contains(where: { $0.id == id }), HandsWindows.element(for: id, pid: getpid()) != nil { return window }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        throw Timeout()
    }

    @MainActor
    private static func waitFor(_ seconds: TimeInterval = 3, _ check: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !check(), Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
    }

    /// Three windows the session opened, two allowed on screen: the least recently used one is minimized, and
    /// naming it brings it back while the next least recent goes.
    @MainActor
    private static func desktop(_ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        var out = [String: Any]()
        executor.tidies = true
        executor.desktop.settings = { HandsDesktopSettings(tidy: true, maxVisible: 2, park: "minimize", onEnd: "leave") }
        var windows = [NSWindow]()
        for (i, title) in ["Agent one", "Agent two", "Agent three"].enumerated() { windows.append(try await agentWindow(title, at: CGFloat(i) * 40)) }
        defer { for window in windows { window.deminiaturize(nil); dismiss(window) } }
        let ids = windows.map { CGWindowID($0.windowNumber) }
        for id in ids { executor.desktop.register(id, pid: getpid(), bundle: "lab", origin: .opened) }
        // A plan in the third window: the first, least recently used, is tucked away.
        executor.receive(command(window: ids[2], plan: "p_desk", [["do": "wait", "ms": 1]]))
        let first = try await sink.next()
        try await waitFor { windows[0].isMiniaturized }
        out["first_status"] = first.string("status")
        out["minimized_after_first"] = windows.map(\.isMiniaturized)
        let targets = executor.targets()
        let parked = targets.first { $0.string("id") == "window:\(ids[0])" }
        out["parked_listed"] = parked?.string("parked") ?? ""
        out["parked_agent"] = parked?.string("agent") ?? ""
        out["parked_events"] = sink.kinds.filter { $0 == "desktop.parked" }.count
        // Failure diagnostics use only the three disposable fixture windows.
        func inventory() -> String {
            let live = executor.desktop.system.windows()
            return ids.map { id in
                guard let entry = executor.desktop.window(id) else { return "untracked" }
                let row = live.first { $0.id == id && $0.pid == getpid() }
                let visible = row.map { $0.onScreen ? "visible" : "off" } ?? "missing"
                let busy = executor.desktop.system.busy(entry) ? "busy" : "free"
                let saved = entry.minimizedElement.flatMap { HandsAX.attribute($0, kAXMinimizedAttribute) as? Bool }
                let state = saved.map { $0 ? "min" : "up" } ?? "unknown"
                let listed = HandsWindows.element(for: id, pid: getpid()) != nil ? "ax" : "unlisted"
                return "\(entry.origin.rawValue)/\(entry.parked?.rawValue ?? "-")/\(visible)/\(busy)/\(listed)/\(state)"
            }.joined(separator: " ")
        }
        out["before_swap"] = inventory()
        // Naming the tucked-away window swaps cleanly: it comes back and the next least recent goes.
        executor.receive(command(window: ids[0], plan: "p_desk2", [["do": "wait", "ms": 1]]))
        let second = try await sink.next()
        out["swap_reply"] = inventory()
        try await waitFor { !windows[0].isMiniaturized && windows[1].isMiniaturized }
        out["second_status"] = second.string("status")
        out["second_reason"] = second.string("reason")
        out["after_swap"] = inventory()
        out["minimized_after_second"] = windows.map(\.isMiniaturized)
        out["visible"] = windows.filter { !$0.isMiniaturized && $0.isVisible }.count

        // Reopening an existing agent window must not turn it into a personal one.
        // A separate window created outside the plan stays outside the budget.
        let personal = try await agentWindow("Existing", at: 120)
        defer { dismiss(personal) }
        windows[2].makeKeyAndOrderFront(nil)
        executor.opener = HandsOpener(
            find: { _ in HandsApps.Found(url: Bundle.main.bundleURL, bundle: "local.foveo.sample", name: "Sample") },
            app: { _ in .success([getpid()]) }, url: { _ in .failure(.init(code: "live_input_off")) }, running: { _ in true })
        executor.receive(["id": "reuse", "kind": "run", "plan_id": "reuse", "approval": "builtin",
                          "plan": ["target": "mac", "intent": "Reuse Sample",
                                   "steps": [["do": "open", "app": "Sample"]]] as JSONObject])
        let reused = try await sink.next()
        out["reused"] = (reused["steps"] as? [JSONObject])?.first?.string("target") == "window:\(ids[2])"
            && executor.desktop.window(ids[2])?.origin == .opened
        out["before_end"] = inventory()
        executor.receive(["id": "end", "kind": "session", "op": "end", "tidy": "hide"])
        let ended = try await sink.next()
        try await waitFor { windows.allSatisfy(\.isMiniaturized) }
        out["clean"] = windows.allSatisfy(\.isMiniaturized) && personal.isVisible && !personal.isMiniaturized
        out["hidden"] = ended["hidden"] as? Int ?? -1
        return out
    }

    /// Same-named windows in one process. Inspect AppKit's actual key window
    /// independently of the Accessibility focus and of the executor's report.
    @MainActor
    private static func handback(_ executor: HandsMacExecutor, _ sink: Sink) async throws -> JSONObject {
        let other = try await agentWindow("Chat", at: -80)
        let editor = NSTextView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        editor.string = "work"
        let work = try await window("Work", editor, size: editor.frame.size)
        let home = try await agentWindow("Chat", at: 80)
        let panel = NSPanel(contentRect: CGRect(x: 200, y: 80, width: 210, height: 100),
                            styleMask: [.titled, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.title = "Accessory"
        panel.level = .normal
        panel.isReleasedWhenClosed = false
        HandsGuard.allowOwn(CGWindowID(panel.windowNumber), true)
        defer { for item in [other, work, home, panel] { dismiss(item) } }
        NSApp.activate(ignoringOtherApps: true)
        home.makeKeyAndOrderFront(nil)
        try await waitFor { NSApp.isActive && home.isKeyWindow }
        executor.labWindowFocus = true
        let workID = work.windowNumber
        let panelID = panel.windowNumber
        let withPanel = HandsAtomic(0)
        let panelInFront = HandsAtomic(0)
        let openDocument: @MainActor @Sendable () -> Void = {
            guard work.attachedSheet == nil else { return }
            work.makeKeyAndOrderFront(nil)
            work.makeFirstResponder(editor)
            if withPanel.value == 1 { panel.order(.above, relativeTo: workID) }
        }
        func focused(_ window: NSWindow) -> Bool {
            guard window.isKeyWindow, NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(),
                  let current = HandsAX.focusedWindow(pid: getpid()) else { return false }
            return HandsAX.windowID(current) == CGWindowID(window.windowNumber)
        }
        executor.opener = HandsOpener(
            find: { _ in HandsApps.Found(url: Bundle.main.bundleURL, bundle: "local.foveo.sample", name: "Sample") },
            app: { _ in
                DispatchQueue.main.sync { openDocument() }
                if withPanel.value == 1 {
                    // AppKit's orderedWindows can omit panels. Require the
                    // actual front-to-back list used for document discovery.
                    let deadline = Date().addingTimeInterval(2)
                    repeat {
                        let shown = HandsWindows.list().filter { $0.pid == getpid() && $0.onScreen }
                        let order = shown.map { Int($0.id) }.filter { $0 == workID || $0 == panelID }
                        if order == [panelID, workID] { panelInFront.value = 1; break }
                        Thread.sleep(forTimeInterval: 0.02)
                    } while Date() < deadline
                }
                return .success([getpid()])
            }, url: { _ in .failure(.init(code: "live_input_off")) }, running: { _ in true })
        var keys = [Int]()
        executor.inputOverride = { event, _ in
            MainActor.assumeIsolated {
                guard event.type == .keyDown else { return }
                keys.append(NSApp.keyWindow?.windowNumber ?? -1)
                if let view = NSApp.keyWindow?.firstResponder as? NSTextView { view.selectAll(nil) }
            }
        }
        defer { executor.inputOverride = nil; sink.onEvent = nil }
        var out: JSONObject = [:]
        func end(_ phase: String) async throws -> Bool {
            executor.receive(["id": "end", "kind": "session", "op": "end"])
            let reply = try await sink.next()
            let returned = reply["returned"] as? Bool == true
            if !returned { out[phase + "_return_reason"] = reply.string("return_reason") }
            return returned
        }
        func run(_ name: String, ask: Bool) {
            var steps: [JSONObject] = [["do": "open", "app": "Sample"]]
            if ask { steps.append(["do": "key", "key": "Meta+a"]) }
            executor.receive(["id": name, "kind": "run", "plan_id": name, "approval": "builtin", "ask": ask ? [2] : [],
                              "plan": ["target": "mac", "intent": "Select sample text",
                                       "finish": "none", "steps": steps] as JSONObject])
        }
        // Observe the entire operation. Merely returning focus at the end
        // would hide a disruptive switch while the plan was running.
        let sample = HandsLab()
        sample.show()
        home.makeKeyAndOrderFront(nil)
        _ = await sample.waitUntilDrivable()
        try await waitFor { focused(home) }
        let activated = HandsAtomic(0)
        let token = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification,
                                                           object: sample.window, queue: .main) { _ in
            activated.value = 1
        }
        let witness = NSTextView(frame: CGRect(x: 12, y: 12, width: 260, height: 100))
        home.contentView?.addSubview(witness)
        guard home.makeFirstResponder(witness) else { throw Timeout() }
        witness.insertText("Keep", replacementRange: NSRange(location: 0, length: 0))
        var quiet = command(window: sample.windowID, plan: "background-form", [
            ["do": "fill", "target": target("textbox", "Name"), "text": "Ada"],
            ["do": "press", "target": target("checkbox", "Subscribe to updates")],
        ])
        var input = quiet["plan"] as? JSONObject ?? [:]
        input["background_only"] = true
        quiet["plan"] = input
        executor.receive(["id": "quiet", "kind": "preview", "plan": input, "routes": true])
        let preview = try await sink.next()
        quiet["binding"] = preview["binding"]
        quiet["receivers"] = (preview["steps"] as? [JSONObject] ?? []).map { $0.string("receiver_id") }
        var invalid = quiet
        var unsupported = input
        unsupported["steps"] = [["do": "key", "key": "Tab"]]
        invalid["plan"] = unsupported
        invalid["receivers"] = [(quiet["receivers"] as? [String])?.first(where: { !$0.isEmpty }) ?? "r1"]
        executor.receive(invalid)
        out["blocked"] = try await sink.next().string("reason")
        sink.onEvent = { event in
            guard event.string("kind") == "step.started", event["step"] as? Int == 1 else { return }
            DispatchQueue.main.async {
                guard home.isKeyWindow, home.firstResponder === witness else { return }
                witness.insertText(" typing", replacementRange: witness.selectedRange())
            }
        }
        executor.receive(quiet)
        let edited = try await sink.next()
        sink.onEvent = nil
        NotificationCenter.default.removeObserver(token)
        out["background_status"] = edited.string("status")
        out["background_steps"] = edited["steps"]
        out["background_front"] = focused(home) && activated.value == 0 && keys.isEmpty &&
            home.firstResponder === witness && witness.string == "Keep typing"
        home.makeFirstResponder(nil)
        witness.removeFromSuperview()
        out["background_values"] = sample.name.stringValue == "Ada" && sample.subscribe.state == .on
        sample.close()
        _ = try await end("background")

        for phase in ["allow", "switch"] {
            home.makeKeyAndOrderFront(nil)
            try await waitFor { focused(home) }
            out[phase + "_ready"] = focused(home)
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            let asking = HandsAtomic(0)
            sink.onEvent = { event in
                if event.string("kind") == "decision.request" {
                    executor.receive(["id": "d", "kind": "decide", "step": 2, "decision": "ask_human"])
                }
                if event.string("kind") == "step.asking" { asking.value = 1 }
            }
            run(phase, ask: true)
            try await waitFor { asking.value == 1 }
            out[phase + "_asked"] = asking.value == 1
            out[phase + "_ask"] = asking.value == 1 && home.isKeyWindow
            if phase == "switch" {
                other.makeKeyAndOrderFront(nil)
                try await waitFor { other.isKeyWindow }
            }
            executor.answerPressed("allow")
            let reply = try await sink.next()
            out[phase + "_plan_returned"] = reply["returned"]
            out[phase + "_plan_return_reason"] = reply.string("return_reason")
            out[phase + "_work"] = firstStep(reply).string("target") == "window:\(workID)"
            out[phase + "_status"] = reply.string("status")
            out[phase + "_reason"] = reply.string("reason")
            if reply.string("reason") == "approval_focus_changed" {
                out[phase + "_detail"] = String(reply.string("context").prefix(130))
            }
            out[phase + "_selection"] = editor.selectedRange().length
            out[phase + "_front"] = phase == "allow" ? home.isKeyWindow : other.isKeyWindow
            out[phase + "_returned"] = try await end(phase)
        }
        out["work_only"] = keys == [workID]
        sink.onEvent = nil
        home.makeKeyAndOrderFront(nil)
        try await waitFor { focused(home) }
        withPanel.value = 1
        run("panel", ask: false)
        let opened = try await sink.next()
        out["panel_reason"] = opened.string("reason")
        out["panel_in_front"] = panelInFront.value == 1
        out["document"] = firstStep(opened).string("target") == "window:\(workID)"
        out["after_open"] = home.isKeyWindow
        panel.orderOut(nil)
        home.orderOut(nil)
        work.makeKeyAndOrderFront(nil)
        out["lost"] = try await end("lost")
        out["no_substitute"] = work.isKeyWindow
        withPanel.value = 0
        let sheet = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 80),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        work.beginSheet(sheet, completionHandler: nil)
        defer { work.endSheet(sheet); sheet.orderOut(nil) }
        try await waitFor { work.attachedSheet === sheet && sheet.isVisible }
        run("modal", ask: false)
        let modalReply = try await sink.next()
        out["modal"] = modalReply.string("reason")
        out["modal_status"] = modalReply.string("status")
        out["modal_target"] = firstStep(modalReply).string("target")
        return out
    }

    /// Meta+w and the Close button close the plan's window cleanly: ok, confirmed, closed, and the plan has no
    /// window after it.
    @MainActor
    private static func close(_ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        var out = [String: Any]()
        let keyed = try await agentWindow("Close with keys", at: 0)
        defer { dismiss(keyed) }
        let editor = NSTextView(frame: keyed.contentView?.bounds ?? .zero)
        keyed.contentView = editor
        keyed.makeFirstResponder(editor)
        // Route File > Close only to this fixture's key window.
        if NSApp.mainMenu == nil { NSApp.mainMenu = NSMenu() }
        let file = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        let menu = NSMenu(title: "File")
        let closeItem = NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        closeItem.target = keyed
        menu.addItem(closeItem)
        file.submenu = menu
        NSApp.mainMenu?.addItem(file)
        defer { NSApp.mainMenu?.removeItem(file) }
        // Keys Foveo sends go to this process's menu, as the active app's would, and nowhere else.
        executor.inputOverride = { event, _ in
            guard event.type == .keyDown, let key = NSEvent(cgEvent: event) else { return }
            DispatchQueue.main.async { _ = NSApp.mainMenu?.performKeyEquivalent(with: key) }
        }
        defer { executor.inputOverride = nil }

        let keyedID = CGWindowID(keyed.windowNumber)
        executor.receive(command(window: keyedID, plan: "p_close", [["do": "key", "key": "Meta+w"], ["do": "wait", "until": ["text": "x"], "ms": 100]]))
        let byKey = try await sink.next()
        out["key_status"] = byKey.string("status")
        out["key_reason"] = byKey.string("reason")
        out["key_step"] = firstStep(byKey)
        out["key_window_open"] = keyed.isVisible
        out["key_listed"] = executor.targets().contains { $0.string("id") == "window:\(keyedID)" }

        let pressed = try await agentWindow("Close with the button", at: 40)
        defer { dismiss(pressed) }
        executor.receive(command(window: CGWindowID(pressed.windowNumber), plan: "p_close2", [["do": "press", "target": target("button", "Close")]]))
        let byButton = try await sink.next()
        out["button_status"] = byButton.string("status")
        out["button_step"] = firstStep(byButton)
        out["button_window_open"] = pressed.isVisible
        return out
    }

    /// A click near the top of a window right under the session bar: the bar glides out of the way first, so the
    /// click is never refused as covered by Foveo.
    @MainActor
    private static func pillDodge(_ lab: HandsLab, _ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        var out = [String: Any]()
        let hud = HandsHUD()
        let session = HandsSession()
        session.presenter = hud
        hud.onFrame = { executor.gate.setPill($0) }
        executor.session = session
        defer { hud.hideNow() }
        guard let screen = lab.window.screen ?? NSScreen.main else { throw Missing() }
        let visible = screen.visibleFrame
        lab.window.setFrameTopLeftPoint(CGPoint(x: visible.midX - lab.window.frame.width / 2, y: visible.maxY))
        session.report(.touch(agent: "lab"))
        try await waitFor { executor.gate.pillFrame != nil }
        let window = try require_(HandsWindows.list().first { $0.id == lab.windowID }?.bounds)
        out["bar_over_window_before"] = executor.gate.pillFrame.map { $0.intersects(window) } ?? false
        executor.receive(["id": "l1", "kind": "look", "input": ["target": "window:\(lab.windowID)"] as JSONObject])
        let look = try await sink.next()
        out["look_overlays"] = (look["overlays"] as? [JSONObject])?.map { $0.string("kind") } ?? []
        executor.inputOverride = { _, _ in }
        defer { executor.inputOverride = nil }
        // Ten points into the window, at its middle: where the bar sat.
        executor.receive(command(lab, [["do": "click_at", "x": Double(window.width / 2), "y": 10, "space": "window"]]))
        let clicked = try await sink.next()
        out["click_status"] = clicked.string("status")
        out["click_reason"] = clicked.string("reason")
        out["click_step_reason"] = firstStep(clicked).string("reason")
        out["click_effect"] = firstStep(clicked).string("effect")
        let point = CGPoint(x: window.midX, y: window.minY + 10)
        out["bar_clear_after"] = !(executor.gate.pillFrame?.contains(point) ?? false)

        // No input may escape between classification and dispatch, even after the person says yes.
        let posted = HandsAtomic(0)
        executor.inputOverride = { _, _ in posted.value += 1 }
        let id = lab.windowID
        let pointStep: JSONObject = ["do": "click_at", "x": 0.5, "y": 0.5]
        defer { sink.onEvent = nil }
        for approval in [false, true] {
            let name = approval ? "approval" : "pause"
            executor.receive(["id": "look_\(name)", "kind": "look", "input": ["target": "window:\(id)"] as JSONObject])
            _ = try await sink.next()
            let width = try require_(HandsWindows.list().first { $0.id == id }?.bounds.width)
            let ready = HandsAtomic(0)
            sink.onEvent = { event in
                switch event.string("kind") {
                case "decision.request": executor.receive(["id": "d", "kind": "decide", "step": 1, "decision": "ask_human"])
                case "step.asking": ready.value = 1
                case "step.finished" where !approval && event["step"] as? Int == 1: executor.gate.pauseByYou(.click)
                case "human.took_over": ready.value = 1
                default: break
                }
            }
            var plan = command(window: id, plan: "resize_\(name)", approval ? [pointStep] : [["do": "wait", "ms": 1], pointStep])
            if approval { plan["ask"] = [1] }
            executor.receive(plan)
            try await waitFor { ready.value == 1 }
            var frame = lab.window.frame
            frame.size.width += 32
            lab.window.setFrame(frame, display: true)
            try await waitFor { HandsWindows.list().first { $0.id == id }?.bounds.width == width + 32 }
            if approval { executor.answerPressed("allow") } else { executor.resumePressed() }
            out["resize_\(name)"] = try await sink.next().string("reason")
        }
        out["resize_events"] = posted.value
        return out
    }

    private struct Missing: Error {}

    private static func require_<T>(_ value: T?) throws -> T {
        guard let value else { throw Missing() }
        return value
    }

    private static func brightness(_ image: CGImage, x: Int, y: Int) -> Int {
        guard x >= 0, y >= 0, x < image.width, y < image.height,
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let _ = Optional(context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return -1 }
        let offset = (y * image.width + x) * 4
        return (Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])) / 3
    }

    /// A table of empty rows: nothing in them to name.
    private final class EmptyRows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        func numberOfRows(in tableView: NSTableView) -> Int { 12 }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { nil }
    }

    /// What a look shows and what a plan can name on a real window: a multi-line text keeps its line breaks, an
    /// unnamed field is found by its value, empty rows fold into one line, select_text then a key that replaces
    /// the selection it made, and a look's picture of a wide window and of one partly off its display.
    @MainActor
    private static func lookQuality(_ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        var out = [String: Any]()
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 1600, height: 420))
        let scroll = NSScrollView(frame: CGRect(x: 20, y: 250, width: 360, height: 150))
        let text = NSTextView(frame: scroll.bounds)
        text.string = "Dear Sam,\nThanks again for the boxes. 👩‍💻"
        scroll.documentView = text
        content.addSubview(scroll)
        let field = NSTextField(string: "Draft subject")
        field.frame = CGRect(x: 20, y: 210, width: 360, height: 24)
        content.addSubview(field)
        let tableScroll = NSScrollView(frame: CGRect(x: 400, y: 160, width: 300, height: 240))
        let table = NSTableView(frame: tableScroll.bounds)
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("c")))
        table.headerView = nil
        let rows = EmptyRows()
        table.dataSource = rows
        table.delegate = rows
        tableScroll.documentView = table
        content.addSubview(tableScroll)
        // On the part of the window any display shows (a CI display may be 1024 points wide).
        let far = NSButton(title: "Far right", target: nil, action: nil)
        far.frame = CGRect(x: 760, y: 30, width: 120, height: 32)
        content.addSubview(far)
        let window = try await window("Look quality", content, size: content.frame.size)
        defer { dismiss(window) }
        let id = CGWindowID(window.windowNumber)
        // The table holds its data source weakly: kept for the whole scenario.
        defer { withExtendedLifetime(rows) {} }
        // Keys reach this process's own key window, and nothing else; pointer events are only captured.
        executor.inputOverride = { event, _ in
            if event.type == .keyDown || event.type == .keyUp { event.postToPid(getpid()) }
        }
        defer { executor.inputOverride = nil }

        executor.receive(["id": "l1", "kind": "look", "input": ["target": "window:\(id)"] as JSONObject])
        let look = try await sink.next()
        let outline = look.string("outline")
        out["outline"] = outline
        out["joiner_kept"] = outline.contains("👩‍💻")
        out["newline_kept"] = outline.contains(#"Dear Sam,\nThanks again"#)
        out["rows_folded"] = outline.contains("row ×") && outline.contains("(unnamed)")
        out["row_lines"] = outline.split(separator: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("row") }.count

        // The unnamed field, by the value it holds.
        executor.receive(command(window: id, plan: "p_value", [
            ["do": "fill", "target": ["role": "textbox", "value": "Draft subject"] as JSONObject, "text": "Final subject"],
        ]))
        let byValue = try await sink.next()
        out["value_status"] = byValue.string("status")
        out["value_field"] = field.stringValue

        // select_text, then a key that replaces what it selected: the plan made that selection, so it is allowed.
        executor.receive(command(window: id, plan: "p_select", [
            ["do": "select_text", "target": ["role": "textbox", "value": "boxes"] as JSONObject, "text": "the boxes"],
            ["do": "key", "key": "Backspace"],
        ]))
        let selected = try await sink.next()
        out["select_status"] = selected.string("status")
        out["select_effects"] = effects(selected)
        out["select_reason"] = selected.string("reason")
        out["select_steps"] = statuses(selected)
        out["select_evidence"] = firstStep(selected).string("evidence")
        out["select_text_after"] = text.string

        // A look in a second window must not change the inputs to the
        // original plan hash. Looking at the original again still changes them.
        let preview: JSONObject = ["id": "preview", "kind": "preview", "plan": [
            "target": "window:\(id)", "steps": [["do": "press", "target": target("button", "Far right")]] as [JSONObject],
        ] as JSONObject]
        executor.receive(preview)
        let before = try await sink.next()
        let sample = NSView(frame: CGRect(x: 0, y: 0, width: 260, height: 180))
        let other = try await self.window("Other", sample, size: sample.frame.size)
        executor.receive(["id": "other", "kind": "look", "input": ["target": "window:\(other.windowNumber)"] as JSONObject])
        let second = try await sink.next()
        dismiss(other)
        window.makeKeyAndOrderFront(nil)
        executor.receive(preview)
        let again = try await sink.next()
        out["scoped_preview"] = before["generation"] != nil && second["generation"] as? Int != before["generation"] as? Int &&
            second["error"] == nil && HandsCanonical.encode(before) == HandsCanonical.encode(again)
        executor.receive(["id": "same", "kind": "look", "input": ["target": "window:\(id)"] as JSONObject])
        let same = try await sink.next()
        executor.receive(preview)
        let refreshed = try await sink.next()
        out["new_generation"] = refreshed["generation"] as? Int == same["generation"] as? Int &&
            refreshed["generation"] as? Int != before["generation"] as? Int

        let edit: JSONObject = ["do": "fill", "target": ["role": "textbox", "value": "Final subject"] as JSONObject, "text": "Unexpected"]
        let pixel: JSONObject = ["do": "click_at", "x": 50, "y": 50, "space": "image"]
        var early = command(window: id, plan: "missing_pixels", [edit, pixel])
        var earlyPlan = early["plan"] as! JSONObject
        earlyPlan["proof"] = "on_stop"
        early["plan"] = earlyPlan
        executor.receive(early)
        let stopped = try await sink.next()
        out["early_pixels"] = stopped.string("reason") == "not_supported" && statuses(stopped) == ["not_run", "failed"] &&
            field.stringValue == "Final subject"
        out["screen_recording"] = CGPreflightScreenCaptureAccess()
        if let meta = stopped["image_meta"] as? JSONObject, let scale = meta["scale"] as? Double {
            let centre = CGPoint(x: far.frame.midX, y: window.frame.height - far.frame.midY)
            let click: JSONObject = ["do": "click_at", "x": Double(centre.x) * scale, "y": Double(centre.y) * scale, "space": "image"]
            executor.receive(command(window: id, plan: "proof_point", [click]))
            let hit = try await sink.next()
            out["proof_point"] = hit.string("status") == "unconfirmed" && firstStep(hit).string("effect") == "sent"
                && (firstStep(hit)["hit"] as? JSONObject)?.string("name") == "Far right"
            executor.receive(command(window: id, plan: "bad_stroke", [edit, [
                "do": "stroke", "space": "image", "points": [[10, 10], [5000, 20], [30, 30]],
            ]]))
            let invalid = try await sink.next()
            out["invalid_stroke"] = invalid.string("reason") == "out_of_bounds" &&
                statuses(invalid) == ["not_run", "failed"] && field.stringValue == "Final subject"
        }

        // A window wider than the picture: space image lands where the picture shows the button.
        executor.receive(["id": "l2", "kind": "look", "input": ["target": "window:\(id)", "image": true] as JSONObject])
        let pictured = try await sink.next()
        if let meta = pictured["image_meta"] as? JSONObject {
            out["wide_meta"] = meta
            let scale = meta["scale"] as? Double ?? 1
            // The button's centre, from the window's top-left, in picture pixels.
            let centre = CGPoint(x: far.frame.midX, y: window.frame.height - far.frame.midY)
            executor.receive(command(window: id, plan: "p_image", [
                ["do": "click_at", "x": Double(centre.x) * scale, "y": Double(centre.y) * scale, "space": "image"],
            ]))
            let clicked = try await sink.next()
            out["image_click_status"] = clicked.string("status")
            out["image_click_effect"] = firstStep(clicked).string("effect")
            out["image_click_hit"] = (firstStep(clicked)["hit"] as? JSONObject)?.string("name") ?? ""
        }

        // Interrupt the final outline from a real control's Accessibility
        // read, after the last step. No timer or input delivery override.
        let tile = Tile("Read marker", enabled: true, frame: CGRect(x: 24, y: 32, width: 110, height: 28))
        content.addSubview(tile)
        let armed = HandsAtomic(0)
        tile.onLabelRead = {
            guard armed.value == 1, HandsMacExecutor.ownerDepth.value > 0 else { return }
            armed.value = 2
            executor.pausePressed()
            executor.resumePressed()
        }
        func finishRead(_ name: String, query: String) async throws -> String {
            var request = command(window: id, plan: name, [["do": "wait", "ms": 10]])
            var plan = request["plan"] as? JSONObject ?? [:]
            plan["finish"] = "look"
            plan["finish_find"] = query
            request["plan"] = plan
            executor.receive(request)
            return try await sink.next().string("context")
        }
        let blank = try await finishRead("scope_empty", query: "\u{200B}")
        // A final result always carries the safety notice, even with no matches.
        out["empty_scope"] = blank == "(nothing matches)\n\n" + HandsRules.note
        let scoped = try await finishRead("scope_ready", query: "Far right")
        out["scoped_read"] = scoped.contains("Far right") && !scoped.contains("Final subject")
        sink.onEvent = { event in
            if event.string("kind") == "step.finished" { armed.value = 1 }
        }
        let interrupted = try await finishRead("scope_paused", query: "Far right")
        sink.onEvent = nil
        tile.onLabelRead = nil
        tile.removeFromSuperview()
        out["interrupted_read"] = armed.value == 2 && !interrupted.contains("Far right") && interrupted.contains("final look")

        // 30% of the window off the right edge of its display: single-window capture renders the full uncropped window.
        if let screen = window.screen ?? NSScreen.main {
            var frame = window.frame
            frame.origin.x = screen.frame.maxX - frame.width * 0.7
            window.setFrame(frame, display: true)
            try await Task.sleep(nanoseconds: 300_000_000)
            out["clipped_expected_width"] = Double(window.frame.width)
            executor.receive(["id": "l3", "kind": "look", "input": ["target": "window:\(id)", "image": true] as JSONObject])
            let clipped = try await sink.next()
            out["clipped_meta"] = clipped["image_meta"] ?? NSNull()
            out["clipped_note"] = clipped.string("outline").split(separator: "\n").last.map(String.init) ?? ""
        }
        // The executor needs the main run loop to inspect this window. End
        // before yielding it, including for the second look still in the queue.
        for key in ["ending", "queued"] {
            executor.receive(["id": key, "kind": "look", "input": ["target": "window:\(id)"] as JSONObject])
        }
        executor.endSession(by: .handsOff)
        let ending = try await sink.next()
        let queued = try await sink.next()
        out["ended_reads"] = [ending, queued].allSatisfy { $0.string("error") == "session_ended" && $0["outline"] == nil }
        return out
    }

    /// A page that moves to another address a moment after a step: a url check waits for it (and for the page to
    /// finish loading), and one that never comes true fails once within_ms runs out.
    @MainActor
    private static func webURL(_ executor: HandsMacExecutor, _ sink: Sink) async throws -> [String: Any] {
        var out = [String: Any]()
        struct Missing: Error, CustomStringConvertible { let description: String }
        guard let executable = Bundle.main.executableURL else { throw Missing(description: "no host executable") }
        let page = """
        <!doctype html><html><body><button id="go" aria-label="Go">Go</button>
        <input type="password" aria-hidden="true">
        <div role="spinbutton" tabindex="0" aria-label="Day" aria-valuemin="1" aria-valuemax="31" aria-valuenow="24">24</div>
        <button id="receipt">No date events</button>
        <script>
        for (const kind of ['input', 'change', 'keydown']) {
          document.addEventListener(kind, () => { document.getElementById('receipt').textContent = 'Date event'; });
        }
        document.getElementById('go').addEventListener('click', () => { setTimeout(() => { location.hash = 'done'; }, 700); });
        </script></body></html>
        """
        // The page lives in a second copy of this host: WebKit builds a page's accessibility only for a reader
        // in another process, which is how Foveo reads every real app.
        let helper = Process()
        helper.executableURL = executable
        helper.arguments = ["--serve-web", page]
        let output = Pipe(), input = Pipe()
        helper.standardOutput = output
        helper.standardInput = input
        try helper.run()
        defer {
            try? input.fileHandleForWriting.close()
            helper.terminate()
        }
        let reader = output.fileHandleForReading
        let line: Data = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var data = Data()
                while !data.contains(10) {
                    let chunk = reader.availableData
                    if chunk.isEmpty { break }
                    data.append(chunk)
                }
                continuation.resume(returning: data)
            }
        }
        guard let served = try? JSONSerialization.jsonObject(with: line) as? JSONObject, let number = served["window"] as? Int else {
            throw Missing(description: "the page host never showed its window: \(String(decoding: line, as: UTF8.self).prefix(200))")
        }
        let id = CGWindowID(number)
        let listed = Date().addingTimeInterval(5)
        while Date() < listed, !HandsWindows.list().contains(where: { $0.id == id }) { try await Task.sleep(nanoseconds: 50_000_000) }
        var seen = ""
        func seek(_ seconds: TimeInterval) async throws -> Bool {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                executor.receive(["id": "l", "kind": "look", "input": ["target": "window:\(id)"] as JSONObject])
                let look = try await sink.next()
                seen = look.string("outline").isEmpty ? "\(look)" : look.string("outline")
                if seen.contains("button \"Go\"") { return true }
                try await Task.sleep(nanoseconds: 200_000_000)
            }
            return false
        }
        let found = try await seek(10)
        out["web_found"] = found
        // A page Accessibility cannot see would skip every check below: that is a failure, not a pass.
        guard found else { throw Missing(description: "the page's Go button never showed to Accessibility; last look: \(seen.prefix(1500))") }
        // Web content uses best-effort masked screenshots when Screen Recording is granted.
        let button = refFor(seen, "button \"Go\"")
        let hasCapture = CGPreflightScreenCaptureAccess()
        for (name, image) in [("window", "window" as Any), ("crop", ["crop": button] as Any)] {
            executor.receive(["id": name, "kind": "look", "input": ["target": "window:\(id)", "image": image] as JSONObject])
            let answer = try await sink.next()
            let meta = answer["image_meta"] as? JSONObject
            out[name] = !button.isEmpty && (hasCapture
                ? answer["image"] != nil && meta?.string("masking") == "best_effort"
                : answer["image"] == nil)
        }
        var proof = command(window: id, plan: "proof", [["do": "wait", "ms": 1]])
        var plan = proof["plan"] as! JSONObject
        plan["proof"] = "final"
        proof["plan"] = plan
        executor.receive(proof)
        let checked = try await sink.next()
        let proofMeta = checked["image_meta"] as? JSONObject
        out["proof"] = checked.string("status") == "done" && (hasCapture
            ? checked["image"] != nil && proofMeta?.string("masking") == "best_effort"
            : checked["image"] == nil)
        // The visible day already matches. That cannot prove a committed date.
        executor.receive(command(window: id, plan: "day_only", [
            ["do": "fill", "target": ["text": "Day", "match": "exact"], "text": "24"], ["do": "wait", "ms": 1],
        ]))
        let partial = try await sink.next()
        out["day_reason"] = partial.string("reason")
        out["day_scope"] = firstStep(partial).string("verification")
        out["day_steps"] = statuses(partial)
        executor.receive(["id": "receipt", "kind": "look", "input": ["target": "window:\(id)"] as JSONObject])
        let receipt = try await sink.next().string("outline")
        out["date_untouched"] = receipt.contains("No date events")
        if out["day_scope"] as? String != "component_only" { out["date_debug"] = String(receipt.prefix(600)) }
        let started = Date()
        executor.receive(command(window: id, plan: "p_url", [
            ["do": "press", "target": target("button", "Go"), "expect": ["url": "#done"] as JSONObject],
        ]))
        let waited = try await sink.next()
        out["url_status"] = waited.string("status")
        out["url_effects"] = effects(waited)
        out["url_reason"] = waited.string("reason")
        out["url_ms"] = Int(Date().timeIntervalSince(started) * 1000)
        executor.receive(command(window: id, plan: "p_never", [
            ["do": "assert", "expect": ["url": "#never", "within_ms": 300] as JSONObject],
        ]))
        let never = try await sink.next()
        out["never_status"] = never.string("status")
        out["never_reason"] = never.string("reason")
        let frozen = HandsAtomic(0)
        sink.onEvent = { event in
            guard event.string("kind") == "step.finished", event["step"] as? Int == 1 else { return }
            input.fileHandleForWriting.write(Data([1]))
            if reader.readData(ofLength: 1) == Data([1]) { frozen.value = 1 }
        }
        executor.receive(command(window: id, plan: "p_freeze", [["do": "wait", "ms": 1], ["do": "wait", "ms": 1]]))
        let stalled = try await sink.next()
        sink.onEvent = nil
        out["frozen"] = frozen.value
        out["stall"] = stalled.string("reason")
        if frozen.value == 1 {
            out["thawed"] = reader.readData(ofLength: 1) == Data([2])
            executor.receive(command(window: id, plan: "p_resume", [["do": "assert", "expect": ["url": "#done"] as JSONObject]]))
            out["resume"] = try await sink.next().string("status")
        }
        return out
    }

    #if DEBUG
    @MainActor package static var questionBrowser: ((URL, String) throws -> Process)?
    @MainActor package static var readerActivity: ((CGPoint) -> Bool)?
    @MainActor package static var clickTestPanel: ((NSWindow, CGPoint) -> Bool)?

    /// Live input belongs only to a child of the hosted Mac test runner.
    /// The bar, gate, executor and foreground transfer are production code.
    @MainActor
    private static func hostedQuestion(_ mode: String) async throws -> JSONObject {
        guard ["allow", "move", "replace", "redraw", "redraw-change", "label", "shift", "check", "picker",
                                             "form", "linked", "reveal", "reveal-hidden", "scroll-activity",
                                             "tab", "activity", "other", "minimized", "expire", "stop",
               "app", "app-activity", "app-other"].contains(mode),
              let launch = questionBrowser, let click = clickTestPanel else { throw Missing() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let chrome = try launch(folder, mode)
        let result: Result<JSONObject, Error>
        do {
            result = .success(try await exerciseQuestion(mode, folder: folder, chrome: chrome, click: click))
        } catch { result = .failure(error) }

        // Do not block the bar's main actor or outlive the host watchdog.
        // Only the child launched for this disposable profile is ours.
        if chrome.isRunning {
            let child = NSRunningApplication(processIdentifier: chrome.processIdentifier)
            chrome.terminate()
            try? await waitFor(2) { !chrome.isRunning }
            if chrome.isRunning, let child, child.processIdentifier == chrome.processIdentifier, !child.isTerminated {
                _ = child.forceTerminate()
                try? await waitFor(1) { !chrome.isRunning }
            }
        }
        guard !chrome.isRunning else { return ["error": "fixture browser did not exit"] }
        return try result.get()
    }

    @MainActor
    private static func exerciseQuestion(_ mode: String, folder: URL, chrome: Process,
                                         click: (NSWindow, CGPoint) -> Bool) async throws -> JSONObject {
        let pid = chrome.processIdentifier
        try await waitFor(10) {
            guard let window = HandsAX.focusedWindow(pid: pid),
                  HandsAX.string(window, kAXTitleAttribute)?.hasPrefix("Sample|ready|0|0") == true,
                  let number = HandsAX.windowID(window),
                  HandsWindows.list().contains(where: { $0.pid == pid && $0.id == number && $0.onScreen }),
                  let document = HandsWindows.element(for: number, pid: pid) else { return false }
            return CFEqual(window, document)
        }
        let browser = try require_(HandsAX.focusedWindow(pid: pid))
        let id = try require_(HandsAX.windowID(browser))
        func at(_ marker: String) -> Bool {
            chrome.isRunning && HandsAX.string(browser, kAXTitleAttribute)?.hasPrefix("Sample|" + marker) == true
        }
        func tabs() -> [HandsNode] {
            var found = [HandsNode]()
            HandsAX.walk(browser, budget: 0.4) { node, _, _ in
                if node.role == "tab" { found.append(node) }
                return node.axRole != "AXWebArea"
            }
            return found
        }
        func siblingActive() -> Bool {
            HandsAX.string(browser, kAXTitleAttribute)?.hasPrefix("Sibling|ready|0|0") == true
        }
        guard at("ready|0|0") else { return ["error": "page"] }
        if mode == "tab" {
            // The first title can appear while Chrome is still opening its
            // other tab. Establish both documents before opening the reader.
            func readyPair() -> Bool {
                let strip = tabs()
                return strip.count == 2 &&
                    strip.contains { $0.selected && $0.name.hasPrefix("Sample|ready|0|0") } &&
                    strip.contains { !$0.selected && $0.name.hasPrefix("Sibling|ready|0|0") }
            }
            try await waitFor(5) { readyPair() }
            guard readyPair() else { return ["error": "initial tabs"] }
        }
        // The reader must be a different app from both Chrome and the bar.
        let file = folder.appendingPathComponent("Reading.txt")
        try "Sample text".write(to: file, atomically: true, encoding: .utf8)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.TextEdit").map(\.processIdentifier)
        let reader = try await NSWorkspace.shared.open([file], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
                                                        configuration: configuration)
        guard reader.bundleIdentifier == "com.apple.TextEdit", !existing.contains(reader.processIdentifier) else { throw Missing() }
        defer { _ = reader.forceTerminate() }
        let readerPID = reader.processIdentifier
        try await waitFor { reader.isActive && HandsAX.focusedWindow(pid: readerPID) != nil }
        let reading = try require_(HandsAX.focusedWindow(pid: readerPID))
        func readingNow() -> Bool {
            reader.isActive && HandsAX.focusedWindow(pid: readerPID).map { CFEqual($0, reading) } == true
        }
        // An active app may still be publishing its first document window.
        func readerReady() -> Bool {
            guard readingNow(), NSWorkspace.shared.frontmostApplication?.processIdentifier == readerPID,
                  let number = HandsAX.windowID(reading),
                  HandsAX.string(reading, kAXSubroleAttribute) == "AXStandardWindow" else { return false }
            return HandsWindows.list().contains { $0.id == number && $0.pid == readerPID && $0.onScreen }
        }
        // Chrome may publish its title before WindowServer finishes registering
        // the document. Require the exact target to remain listed behind the reader.
        func browserReady() -> Bool {
            guard at("ready|0|0"), HandsWindows.list().contains(where: { $0.id == id && $0.pid == pid && $0.onScreen }),
                  let listed = HandsWindows.element(for: id, pid: pid) else { return false }
            return CFEqual(browser, listed)
        }
        // Both applications are still launching. Wait for the same reader
        // and browser to survive a run-loop turn before testing a transfer.
        var consecutiveReads = 0
        try await waitFor {
            consecutiveReads = readerReady() && browserReady() ? consecutiveReads + 1 : 0
            return consecutiveReads >= 2
        }
        guard readerReady() else { return ["error": "reader"] }
        guard consecutiveReads >= 2, browserReady() else { return ["error": "browser"] }
        let service = HandsService(directory: folder, liveInput: true)
        let executor = service.executor
        executor.tidies = false
        let sink = Sink()
        executor.sink = sink
        defer { service.hud.hideNow() }
        let appQuestion = mode.hasPrefix("app")
        func calculators() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator")
        }
        if appQuestion {
            guard calculators().isEmpty else { return ["error": "existing calculator"] }
            let policy: JSONObject = ["ask_apps": ["com.apple.calculator"]]
            try PrivateFile.write(JSONSerialization.data(withJSONObject: policy), to: service.policy.file)
        }
        defer { if appQuestion { calculators().forEach { _ = $0.terminate() } } }
        var steps = [JSONObject]()
        if mode == "move" {
            // The first shortcut moves focus. The second leaves the selected
            // address unchanged and must still warn before the approval.
            steps.append(["do": "key", "key": "Meta+l"])
            steps.append(["do": "key", "key": "Meta+l"])
            steps.append(["do": "key", "key": "Escape"])
        }
        steps.append(["do": "focus", "target": target("textbox", "Quantity")])
        steps.append(appQuestion ? ["do": "open", "app": "Calculator"]
                     : ["do": "press", "target": target("button", "Record sample")])
        var request = command(window: id, plan: "sample", steps)
        request["approval"] = appQuestion ? "builtin" : "external"
        if !appQuestion { request["ask"] = [steps.count] }
        request["decision_timeout_ms"] = mode == "expire" ? 1600 : 10000
        if mode == "scroll-activity" {
            sink.onEvent = { [weak executor] event in
                guard event.string("kind") == "step.started", event.string("do") == "press",
                      let gate = executor?.gate,
                      let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                           wheel1: 1, wheel2: 0, wheel3: 0) else { return }
                let point = CGPoint(x: 1, y: 1)
                guard !gate.inScrollZone(point), !gate.pillContains(point) else { return }
                let before = gate.inputStamp
                scroll.location = point
                scroll.post(tap: .cghidEventTap)
                let end = Date().addingTimeInterval(0.5)
                while gate.inputStamp == before && Date() < end { Thread.sleep(forTimeInterval: 0.01) }
            }
        }
        executor.receive(request)
        var stamp = executor.gate.inputStamp
        var other: HandsLab?
        defer { other?.close() }
        @MainActor func answer() async throws -> JSONObject {
            try await waitFor(8) { service.hud.snapshot.asking != nil }
            guard let question = service.hud.snapshot.asking, executor.gate.current == .asking else {
                return ["error": "question"]
            }
            stamp = executor.gate.inputStamp
            let first = try require_(service.hud.pillFrame)
            try await waitFor(2.0) { at("away|0|0") }
            var result: JSONObject = ["reader": readingNow(), "away": at("away|0|0"),
                                      "tap": executor.takeover.isActive]
            if mode == "redraw" || mode == "redraw-change" {
                try await waitFor(3) { at("away|0|0|redrawn") }
                guard at("away|0|0|redrawn") else { return ["error": "no redraw"] }
            }
            if mode == "move" {
                _ = service.hud.dodge([first])
                result["moved"] = service.hud.pillFrame?.origin != first.origin
            } else if mode == "tab" {
                let siblings = tabs().filter { $0.name.hasPrefix("Sibling|ready|0|0") && !$0.selected }
                guard siblings.count == 1, let sibling = siblings.first,
                      AXUIElementPerformAction(sibling.element, kAXPressAction as CFString) == .success
                else { return ["error": "tab"] }
                try await waitFor { siblingActive() }
            } else if mode == "minimized" {
                guard readingNow(), chrome.isRunning, HandsAX.windowID(browser) == id,
                      AXUIElementSetAttributeValue(browser, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
                else { return ["error": "minimize"] }
                try await waitFor { HandsAX.attribute(browser, kAXMinimizedAttribute) as? Bool == true }
            } else if mode.hasSuffix("other") {
                other = try await lab()
                NSApp.activate(ignoringOtherApps: true)
                other?.show(activate: true)
                try await waitFor { other?.window.isKeyWindow == true }
            } else if mode == "activity" || mode == "app-activity" {
                guard readingNow(), let activity = readerActivity,
                      activity(CGPoint(x: first.midX, y: first.midY)) else { return ["error": "reader input"] }
                try await waitFor(1) { executor.gate.inputStamp != stamp }
            }
            if mode != "expire" {
                try await Task.sleep(for: .milliseconds(350))
                let title = mode == "stop" ? "Stop" : "Allow"
                guard let number = service.hud.windowNumbers.first,
                      let panel = NSApp.windows.first(where: { $0.windowNumber == number }) as? HandsPanel else { return ["error": "panel"] }
                if mode == "move", let path = ProcessInfo.processInfo.environment["FOVEO_BAR_PROOFS"] {
                    guard question.headsUp != nil, let view = panel.contentView,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return ["error": "proof"] }
                    // Capture only the test bar's warning about the unconfirmed previous step.
                    view.cacheDisplay(in: view.bounds, to: rep)
                    let png = try require_(rep.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: path).appendingPathComponent("approval-unconfirmed-before.png"))
                }
                var matches = [CGRect]()
                // Activation can transiently remove the panel's AX children.
                // Wait for this question's button, then click at most once.
                var partial = true
                try await waitFor(3.0) {
                    matches.removeAll()
                    guard service.hud.snapshot.asking?.questionID == question.questionID,
                          executor.gate.current == .asking, panel.windowNumber == number else { return true }
                    guard let window = HandsWindows.element(for: CGWindowID(number), pid: getpid()) else { return false }
                    partial = HandsAX.walk(window, budget: 0.6, strict: true) { node, _, _ in
                        if node.role == "button", node.name == title, let frame = node.frame { matches.append(frame) }
                        return true
                    }
                    return matches.count > 1 || (!partial && matches.count == 1)
                }
                guard !partial, matches.count == 1, let frame = matches.first else { return ["error": "button", "matches": matches.count] }
                let point = CGPoint(x: frame.midX, y: frame.midY)
                guard service.hud.snapshot.asking?.questionID == question.questionID, executor.gate.current == .asking,
                      HandsHUD.topLeft(panel.frame).contains(point), click(panel, point) else { return ["error": "click"] }
            }
            return result
        }
        let cancel: JSONObject = ["kind": "stop", "plan_id": "sample", "action": "stop"]
        var result: JSONObject
        do {
            result = try await answer()
        } catch {
            executor.receive(cancel)
            _ = try? await sink.next()
            throw error
        }
        if result["error"] != nil {
            executor.receive(cancel)
            let stopped = try await sink.next()
            result["result"] = stopped.string("reason")
            result["steps"] = (stopped["steps"] as? [JSONObject])?.map { $0.string("status") }.joined(separator: ",")
            let detail = stopped.string("context")
            result["switch"] = ["different identities", "starting window", "same window", "before the step"]
                .filter { detail.localizedCaseInsensitiveContains($0) }.joined(separator: ",")
            return result
        }
        let reply = try await sink.next()
        try await Task.sleep(for: .milliseconds(250))
        result["status"] = reply.string("status")
        result["reason"] = reply.string("reason")
        result["activity"] = executor.gate.inputStamp != stamp
        if mode == "redraw" {
            // Read only. The renderer can publish the final title after
            // the bar returns to the reader. Never send another press.
            try await waitFor(2) { at("away|1|1") }
            result["evidence"] = (reply["steps"] as? [JSONObject])?.last?.string("evidence")
        }
        if mode == "redraw" || reply.string("reason") == "target_changed" {
            let detail = reply.string("context")
            result["failedCheck"] = ["approved control", "approved button", "approved page", "press point"]
                .filter { detail.localizedCaseInsensitiveContains($0) }.joined(separator: ",")
        }
        result["once"] = at("away|1|1")
        if mode == "reveal" || mode == "reveal-hidden" {
            // The scroll listener and Chrome's background window title may
            // settle after the executor stops. Require the mutation AND zero events.
            let expected = mode == "reveal" ? "scrolled|0|0" : "hidden|0|0"
            try await waitFor(2) { at(expected) }
            result["untouched"] = at(expected)
            result["stillClipped"] = at("away|0|0")
        } else if mode == "tab" {
            let strip = tabs()
            result["untouched"] = siblingActive() && strip.count == 2 &&
                strip.contains { !$0.selected && $0.name.hasPrefix("Sample|away|0|0") } &&
                strip.contains { $0.selected && $0.name.hasPrefix("Sibling|ready|0|0") }
        } else {
            result["untouched"] = at("away|0|0")
        }
        result["other"] = other?.window.isKeyWindow == true
        result["back"] = readingNow()
        if appQuestion { result["opened"] = calculators().count }
        if mode == "minimized" {
            result["minimized"] = HandsAX.attribute(browser, kAXMinimizedAttribute) as? Bool == true
        }
        result["effect"] = (reply["steps"] as? [JSONObject])?.last?.string("effect")
        return result
    }
    #endif

    @MainActor
    final class PaintedButton: NSButton {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.setFill()
            bounds.fill()
            ("Review" as NSString).draw(at: CGPoint(x: 18, y: 12), withAttributes: [
                .font: NSFont.boldSystemFont(ofSize: 26), .foregroundColor: NSColor.black
            ])
        }
    }

    @MainActor
    final class ParcelList: NSObject {
        let first = NSButton(title: "Parcel", target: nil, action: nil)
        let second = NSButton(title: "Parcel", target: nil, action: nil)
        let status = NSTextField(labelWithString: "Ready")
        let noise = NSTextField(labelWithString: "Clock")
        var presses = 0

        @objc func dropOne() {
            presses += 1
            noise.stringValue = "Tick"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [self] in
                first.removeFromSuperview()
                status.stringValue = "Parcel updated"
            }
        }

        @objc func ignore() { noise.stringValue = "Another tick" }
    }

    @MainActor
    private static func visualReceipts(_ executor: HandsMacExecutor, _ sink: Sink) async throws -> JSONObject {
        let list = ParcelList()
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 540, height: 360))
        let group = NSView(frame: CGRect(x: 10, y: 180, width: 500, height: 160))
        group.setAccessibilityElement(true)
        group.setAccessibilityRole(.group)
        group.setAccessibilityLabel("Dispatch queue")
        root.addSubview(group)
        let drop = NSButton(title: "Drop one", target: list, action: #selector(ParcelList.dropOne))
        HandsLab.link(drop, to: list.status)
        let ignored = NSButton(title: "Ignore", target: list, action: #selector(ParcelList.ignore))
        for (i, button) in [list.first, list.second, drop, ignored].enumerated() {
            button.frame = CGRect(x: 8, y: i * 36, width: 160, height: 32)
            group.addSubview(button)
        }
        list.status.frame = CGRect(x: 200, y: 70, width: 250, height: 32)
        list.noise.frame = CGRect(x: 200, y: 110, width: 250, height: 32)
        group.addSubview(list.status)
        group.addSubview(list.noise)
        let painted = PaintedButton(frame: CGRect(x: 26, y: 55, width: 150, height: 56))
        painted.title = ""
        root.addSubview(painted)
        let secret = NSSecureTextField(frame: CGRect(x: 220, y: 45, width: 210, height: 32))
        let canary = "HiddenLabWord"
        secret.stringValue = canary
        root.addSubview(secret)
        let host = try await window("Sorting", root, size: root.frame.size)
        host.makeFirstResponder(nil)
        defer { dismiss(host) }
        let id = CGWindowID(host.windowNumber)
        func look(_ extra: JSONObject = [:]) async throws -> JSONObject {
            var input = extra
            input["target"] = "window:\(id)"
            executor.receive(["id": "read", "kind": "look", "revision_scope": "host", "input": input])
            return try await sink.next()
        }
        let original = try await look()
        let paintedLook = try await look(["visual": "labels"])
        let ref = refFor(paintedLook.string("outline"), "button [g")
        var plan = command(window: id, plan: "parcel", [["do": "press", "target": target("button", "Drop one")]])
        var input = plan["plan"] as? JSONObject ?? [:]
        input["finish"] = "diff"
        plan["plan"] = input
        executor.receive(plan)
        let finished = try await sink.next()
        let delta = try await look(["since_revision": original.string("revision")])
        executor.receive(command(window: id, plan: "clock", [["do": "press", "target": target("button", "Ignore")]]))
        let clock = try await sink.next()
        var report: JSONObject = [
            "ref": !ref.isEmpty, "count": list.presses, "ack": finished.string("status"),
            "removed": finished.string("context").contains("- button \"Parcel\""),
            "parent": finished.string("context").contains("Dispatch queue"),
            "delta": delta.string("view") == "delta" && delta.string("outline").contains("- button \"Parcel\""),
            "noise": clock.string("status")
        ]
        // Use the real native view at both backing scales even on hosts
        // without Screen Recording. Keep the synthetic crop off the disk.
        for scale in [1, 2] {
            let w = 200 * scale, h = 88 * scale
            guard let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw Timeout() }
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
            context.translateBy(x: 14, y: 18)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            painted.draw(painted.bounds)
            NSGraphicsContext.restoreGraphicsState()
            guard let pixels = context.makeImage(), let frame = HandsShot.masked(pixels, masks: []) else { throw Timeout() }
            let area = CGRect(x: -70, y: 24, width: 200, height: 88)
            let item = HandsVision.Candidate(ref: ref, box: CGRect(x: -56, y: 38, width: 150, height: 56), unnamed: true)
            let result = await Task.detached {
                func read(_ candidates: [HandsVision.Candidate]) -> [JSONObject] {
                    HandsVision.render(.init(candidates: candidates, marks: false, budget: 400),
                                       frame: frame, area: area, valid: { true }).1
                }
                var matched = false
                for _ in 0..<5 where !matched {
                    let hint = read([item]).first
                    matched = hint?.string("ref") == ref && hint?.string("label").lowercased() == "review"
                }
                guard matched, read([item, item]).isEmpty else { return false }
                // The same readable word must disappear when a moving
                // sensitive region covers it, even with marks requested.
                let mask = HandsShot.pixels(item.box, area: area, scale: CGSize(width: scale, height: scale), height: h)
                guard let covered = HandsShot.masked(pixels, masks: [mask]) else { return false }
                guard let (crop, shown) = covered.crop(to: item.box.insetBy(dx: -5, dy: -5), in: area) else { return false }
                let hidden = HandsVision.render(.init(candidates: [item], marks: true, budget: 400),
                                                frame: crop, area: shown, valid: { true })
                return hidden.1.isEmpty && (0..<30).contains(brightness(hidden.0, x: hidden.0.width / 2, y: hidden.0.height / 2))
            }.value
            report["scale\(scale)"] = result
        }
        var safe = true
        for offset in [0, 40] {
            secret.setFrameOrigin(CGPoint(x: 220 + offset, y: 45))
            host.displayIfNeeded()
            let shot = try await look(["visual": "marks"])
            safe = safe && !String(describing: shot["visual_hints"]).contains(canary) && !shot.string("outline").contains(canary)
            if let data = Data(base64Encoded: String(shot.string("image").dropFirst("data:image/jpeg;base64,".count))),
               let source = CGImageSourceCreateWithData(data as CFData, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                let box = secret.convert(secret.bounds, to: nil)
                let scale = CGFloat(image.width) / host.frame.width
                let value = brightness(image, x: Int(box.midX * scale), y: Int((host.frame.height - box.midY) * scale))
                safe = safe && (0..<120).contains(value)
            } else {
                safe = safe && shot["visual_hints"] == nil && shot["image"] == nil
            }
        }
        report["safe"] = safe
        return report
    }

    @MainActor
    private static func body(_ scenario: String) async throws -> [String: Any] {
        #if DEBUG
        if scenario.hasPrefix("question-") {
            return try await hostedQuestion(String(scenario.dropFirst("question-".count)))
        }
        #endif
        if scenario == "rehearsal" { return try await rehearsal(trusted: true) }
        if scenario == "rehearsal-untrusted" { return try await rehearsal(trusted: false) }
        let lab = try await lab()
        defer { lab.close() }
        if ["reliability", "close", "look-quality", "safety-keys", "safety-fill", "controls"].contains(scenario) {
            NSApp.activate(ignoringOtherApps: true)
            lab.window.makeKeyAndOrderFront(nil)
            try await waitFor { NSApp.isActive && lab.window.isKeyWindow }
        }
        let executor = HandsMacExecutor(liveInput: false)
        let sink = Sink()
        executor.sink = sink
        defer { withExtendedLifetime(sink) {} }

        switch scenario {
        case "eight":
            let clipboard = NSPasteboard.general.changeCount
            executor.receive(command(lab, [
                ["do": "fill", "target": target("textbox", "Name"), "text": "Ada Lovelace"],
                ["do": "fill", "target": target("textbox", "Email"), "text": "ada@example.com"],
                ["do": "select", "target": target("combobox", "Plan"), "option": "Pro"],
                ["do": "toggle", "target": target("checkbox", "Subscribe to updates"), "on": true],
                ["do": "press", "target": target("button", "Save")],
                ["do": "wait", "until": ["text": "Saved for Ada"], "ms": 3000],
                ["do": "assert", "expect": ["visible": target("button", "Save")]],
                ["do": "focus", "target": target("textbox", "Email")],
            ]))
            let result = try await sink.next()
            return ["status": result.string("status"), "steps": statuses(result), "name": lab.name.stringValue,
                    "email": lab.email.stringValue, "plan": lab.plan.titleOfSelectedItem ?? "", "subscribed": lab.subscribe.state == .on,
                    "saves": lab.saves, "clipboard_unchanged": NSPasteboard.general.changeCount == clipboard,
                    "finished_events": sink.kinds.filter { $0 == "step.finished" }.count]

        case "look":
            note([:], "read sample")
            executor.receive(["id": "l1", "kind": "look", "input": ["target": "window:\(lab.windowID)"] as JSONObject])
            let look = try await sink.next()
            let outline = look.string("outline")
            let line = outline.split(separator: "\n").first { $0.contains("button \"Save\"") } ?? ""
            let ref = line.range(of: "[").flatMap { open in line.range(of: "]").map { String(line[open.upperBound..<$0.lowerBound]) } } ?? ""
            note([:], "press sample")
            executor.receive(command(lab, [["do": "press", "target": ["ref": ref]]]))
            let pressed = try await sink.next()
            let savesAfterPress = lab.saves
            lab.save.removeFromSuperview()
            note([:], "check removed control")
            executor.receive(command(lab, [["do": "press", "target": ["ref": ref]]]))
            let stale = try await sink.next()
            return ["outline": outline, "ref": ref, "window": (look["binding"] as? JSONObject)?["window"] as? Int ?? 0,
                    "lab_window": Int(lab.windowID), "pressed": pressed.string("status"), "saves_after_press": savesAfterPress,
                    "stale_status": stale.string("status"), "stale_reason": stale.string("reason"), "saves_after_stale": lab.saves]

        case "guards":
            executor.receive(command(lab, [["do": "fill", "target": target("textbox", "Password"), "text": "hunter2"]]))
            let secure = try await sink.next()
            // A password handback outlives its plan. Cleanup and a new plan must both wait.
            executor.receive(["id": "cleanup", "kind": "session", "op": "end"])
            let cleanup = try await sink.next()
            executor.receive(command(lab, [["do": "press", "target": target("button", "Save")]]))
            let held = try await sink.next()
            executor.resumePressed()
            executor.receive(command(lab, [["do": "press", "target": target("textbox", "a")]]))
            let ambiguous = try await sink.next()
            HandsGuard.allowOwn(lab.windowID, false)
            let listed = executor.targets().contains { $0.string("id") == "window:\(lab.windowID)" }
            executor.receive(command(lab, [["do": "press", "target": target("button", "Save")]]))
            let own = try await sink.next()
            return ["secure_reason": secure.string("reason"), "password_empty": lab.password.stringValue.isEmpty,
                    "cleanup_state": cleanup.string("state"), "held_reason": held.string("reason"),
                    "ambiguous_reason": ambiguous.string("reason"), "ambiguous_context": ambiguous.string("context"),
                    "own_listed": listed, "own_status": own.string("status"), "own_reason": own.string("reason"), "saves": lab.saves]

        case "takeover":
            // The person takes over as soon as the first step finishes.
            sink.onEvent = { event in
                if event.string("kind") == "step.finished", event["step"] as? Int == 1 { executor.gate.pauseByYou(.pointer) }
            }
            executor.receive(command(lab, [
                ["do": "fill", "target": target("textbox", "Name"), "text": "Grace"],
                ["do": "press", "target": target("button", "Save")],
            ]))
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let paused = executor.gate.current == .pausedByYou
            let savesWhilePaused = lab.saves
            let tookOver = sink.kinds.contains("human.took_over")
            executor.resumePressed()
            let result = try await sink.next()
            return ["paused": paused, "saves_while_paused": savesWhilePaused, "took_over_event": tookOver,
                    "status": result.string("status"), "saves": lab.saves, "resumed_event": sink.kinds.contains("plan.resumed")]

        case "stop":
            sink.onEvent = { event in
                if event.string("kind") == "step.started", event["step"] as? Int == 2 { executor.stopPressed() }
            }
            executor.receive(command(lab, [
                ["do": "fill", "target": target("textbox", "Name"), "text": "Grace"],
                ["do": "press", "target": target("button", "Save")],
                ["do": "press", "target": target("button", "Save")],
            ]))
            let result = try await sink.next()
            return ["status": result.string("status"), "steps": statuses(result), "saves": lab.saves]

        case "mcp":
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("foveo-hands-lab-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: folder) }
            let hub = LocalHub(directory: folder.appendingPathComponent(".foveo"))
            let url = try await hub.start()
            defer { hub.stop() }
            let hands = HandsHub(directory: hub.store.directory, store: hub.store)
            hub.install(hands)
            _ = try hands.policy.write(["enabled": true], store: hub.store)
            let local = HandsLocalSink(hub: hands)
            executor.sink = local
            defer { withExtendedLifetime(local) {} }
            hands.attach(executor)
            let token = try hub.store.prepare()
            var request = URLRequest(url: url.appendingPathComponent("mcp"), timeoutInterval: 30)
            request.httpMethod = "POST"
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "hands_run", "arguments": [
                    "intent": "Fill in the sample", "target": "window:\(lab.windowID)", "request_id": "r1",
                    "finish": "none", "steps": [
                        ["do": "fill", "target": target("textbox", "Name"), "text": "Ada"],
                        ["do": "press", "target": target("button", "Save")],
                    ],
                ] as JSONObject] as JSONObject,
            ] as JSONObject)
            let (data, _) = try await URLSession(configuration: .ephemeral).data(for: request)
            let reply = (try JSONSerialization.jsonObject(with: data) as? JSONObject)?["result"] as? JSONObject ?? [:]
            let text = ((reply["content"] as? [JSONObject])?.first)?.string("text") ?? "{}"
            let result = (try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONObject) ?? [:]
            let log = hands.policy.recent(limit: 50)
            let logText = String(decoding: (try? Data(contentsOf: hands.policy.directory.appendingPathComponent("hands/log.jsonl"))) ?? Data(), as: UTF8.self)
            hands.attach(nil)
            return ["status": result.string("status"), "saves": lab.saves, "name": lab.name.stringValue,
                    "logged_finish": log.contains { $0.string("kind") == "plan.finished" }, "log_has_text": logText.contains("\"Ada\"")]

        case "open":
            // A plan on "mac" starts with no window: a step that needs one stops before acting.
            func onMac(_ id: String, _ steps: [JSONObject]) -> JSONObject {
                ["id": id, "kind": "run", "plan_id": "p_\(id)", "approval": "builtin", "ask": [Int](),
                 "plan": ["target": "mac", "intent": "Open the sample", "finish": "none", "steps": steps] as JSONObject]
            }
            executor.receive(onMac("none", [["do": "press", "target": target("button", "Save")]]))
            let none = try await sink.next()
            // Its open binds the window that came forward, and the rest of the plan acts there through real
            // Accessibility. The stand-in opener "opens" this sample (nothing real ever launches here).
            let opened = HandsAtomic(0)
            executor.opener = HandsOpener(
                find: { $0 == "Sample" ? HandsApps.Found(url: Bundle.main.bundleURL, bundle: "local.foveo.sample", name: "Sample") : nil },
                app: { _ in opened.value += 1; return .success([getpid()]) },
                url: { _ in .failure(.init(code: "live_input_off")) })
            executor.receive(onMac("open", [
                ["do": "open", "app": "Sample"],
                ["do": "fill", "target": target("textbox", "Name"), "text": "Ada"],
                ["do": "press", "target": target("button", "Save")],
            ]))
            let result = try await sink.next()
            let first = (result["steps"] as? [JSONObject])?.first ?? [:]
            return ["none_status": none.string("status"), "none_reason": none.string("reason"), "status": result.string("status"),
                    "steps": statuses(result), "effects": effects(result), "target": first.string("target"), "lab_window": Int(lab.windowID),
                    "opened": Int(opened.value), "name": lab.name.stringValue, "saves": lab.saves]

        case "visual-receipts": return try await visualReceipts(executor, sink)
        case "reliability":
            return try await reliability(lab, executor, sink)

        case "audit":
            return try await audit(lab, executor, sink)

        case "audit-menu":
            return try await auditMenu(lab, executor, sink)

        case "safety-fill":
            return try await safetyFill(lab, executor, sink)

        case "safety-menu":
            return try await safetyMenu(lab, executor, sink)

        case "list-navigation": return try await listNavigation(executor, sink)
        case "controls": return try await controls(lab, executor, sink)
        case "documents": return try await documents(executor, sink)
        case "safety-keys":
            return try await safetyKeys(lab, executor, sink)

        case "handback":
            return try await handback(executor, sink)

        case "desktop":
            return try await desktop(executor, sink)

        case "close":
            return try await close(executor, sink)

        case "pill-dodge":
            return try await pillDodge(lab, executor, sink)

        case "look-quality":
            return try await lookQuality(executor, sink)

        case "web-url":
            return try await webURL(executor, sink)

        default:
            return ["error": "unknown scenario"]
        }
    }
}
