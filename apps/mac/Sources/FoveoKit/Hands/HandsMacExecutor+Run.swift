import AppKit
import ApplicationServices

extension HandsMacExecutor {
    func run(_ command: JSONObject) throws -> JSONObject {
        let planId = command.string("plan_id")
        let plan = command["plan"] as? JSONObject ?? [:]
        let steps = plan["steps"] as? [JSONObject] ?? []
        let ask = Set(command["ask"] as? [Int] ?? [])
        let approval = command.string("approval")
        let intent = plan.string("intent")
        let pace = Self.pace(person: personPace(), plan: plan["pace"] as? String)
        var results: [JSONObject] = steps.indices.map { ["i": $0 + 1, "status": "not_run"] }
        func finish(_ status: String, _ reason: String? = nil, context: String? = nil) -> JSONObject {
            var out: JSONObject = ["status": status, "steps": results, "returned": false,
                                   "return_reason": "The plan stopped before it could check the starting window."]
            if let reason, !reason.isEmpty { out["reason"] = String(reason.prefix(64)) }
            if let context, !context.isEmpty { out["context"] = String((context + "\n\n" + HandsRules.note).prefix(16000)) }
            return out
        }

        // The gate first, with any Stop or Pause that arrived early, so nothing comes forward after a Stop.
        mailbox.reset()
        scopedQuestions = command["decision_timeout_ms"] != nil
        decisionTimeout = Double(command["decision_timeout_ms"] as? Int ?? 120_000) / 1000
        handoffDeadline = (command["decision_deadline_ms"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        let admitted = stateLock.withLock { () -> [CGWindowID: Observation]? in
            guard !handingBack else { return nil }
            gate.begin()
            if holdNext.value == 1 { gate.pauseByYou(.pill) }
            current = planId
            planEnds = ends
            decidedApps.removeAll()
            runApproval = approval
            return observations
        }
        guard let observed = admitted else { return finish("stopped_by_user", "paused_by_user", context: "Wait for the person to Resume or End.") }
        defer {
            stateLock.withLock {
                gate.end()
                current = nil
                stepImageMap = nil
                stepSelection = nil
            }
        }
        report(.touch(agent: command["agent"] as? String))
        let early = stateLock.withLock { earlyStop.removeValue(forKey: planId) }
        if early == "stop" { gate.stop(byYou: false, .agent) } else if early == "pause" { gate.pauseByAgent() }
        let initialPauses = gate.observe().pauses
        var cursor = 0
        var stop: (status: String, reason: String, detail: String?, candidates: [String])?
        var blockedByMenu = false
        var pausedAt: Date?
        /// While paused: the pill offers Resume (said once), for at most nine minutes, then carrying on. False when
        /// the pause ran out and stopped the plan.
        func holdWhilePaused() -> Bool {
            while gate.isPaused {
                if pausedAt == nil {
                    pausedAt = Date()
                    paused(byYou: gate.current == .pausedByYou)
                }
                Thread.sleep(forTimeInterval: 0.03)
                if let since = pausedAt, Date().timeIntervalSince(since) > 9 * 60 {
                    gate.stop(byYou: false, .agent)
                    stop = ("stopped", "pause_timeout", nil, [])
                    return false
                }
            }
            if pausedAt != nil {
                pausedAt = nil
                if gate.isRunning, cursor < steps.count { acting(intent, "Carrying on", cursor + 1, of: steps.count) }
            }
            return true
        }

        // A held plan waits even before binding. Bringing forward a tucked app is itself a visible action.
        guard holdWhilePaused(), !gate.isStopped else {
            let status = gate.current == .stoppedByYou ? "stopped_by_user" : "stopped"
            report(.planEnded(status: status, text: "Stopped", handback: false))
            return finish(status, stop?.reason ?? status, context: "Stopped. Nothing ran.")
        }

        // A plan on "mac" starts with no window; its open binds one. Any other plan binds now, bringing a
        // window on another Space forward first (never once a Stop or Pause has landed).
        let tapOn = liveInput && takeover.start()
        if liveInput, !tapOn { Log.app.notice("hands.tap.unavailable") }
        let initialInput = gate.inputStamp
        let initialWindow = captureOrigin()
        var attemptedSwitch = false
        let firstAction = steps.firstIndex { !["wait", "assert"].contains($0.string("do")) }
        let needsKeyboard = steps.prefix { $0.string("do") != "open" }.contains { Self.typing.contains($0.string("do")) }
        var handback = false
        stateLock.withLock {
            if ends == planEnds {
                sessionWork = nil
                mayReturn = (tapOn || labWindowFocus) && !gate.recentInput && gate.inputStamp == initialInput
            }
        }
        defer { takeover.stop() }

        // All reads (including proof) finish in the work window. Verify the
        // actual foreground window before sending the result to either hub.
        func complete(_ reply: JSONObject) -> JSONObject {
            var out = reply
            let safe = !handback && gate.isRunning && gate.observe().pauses == initialPauses &&
                gate.inputStamp == initialInput && !gate.recentInput
            let (origin, work, permitted) = stateLock.withLock { () -> (ReturnWindow?, ReturnWindow?, Bool) in
                guard ends == planEnds else { return (nil, nil, false) }
                mayReturn = mayReturn && safe
                return (sessionBackTo, sessionWork, mayReturn)
            }
            guard let origin else {
                out["return_reason"] = "No safe starting window was available for this session."
                return out
            }
            // Never chase a person who has moved on, including at session end.
            if permitted, !isFront(origin) { _ = returnForReading(since: initialPauses, input: initialInput) }
            stateLock.withLock { if ends == planEnds { mayReturn = false } }
            if isFront(origin) {
                out["returned"] = true
                out["return_reason"] = nil
            } else if handback {
                out["return_reason"] = "The work window was left for the person to take over."
            } else if !safe || gate.observe().pauses != initialPauses || gate.recentInput || gate.inputStamp != initialInput {
                out["return_reason"] = "Focus was left alone after a pause, stop or change of activity."
            } else if !permitted {
                out["return_reason"] = "Foveo could not safely monitor changes of focus."
            } else if let work, !isFront(work) {
                out["return_reason"] = "The work window lost focus. Foveo left the new window alone."
            } else {
                out["return_reason"] = "The exact starting window could not be restored safely."
            }
            return out
        }
        var bound: Bound?
        let usesPicture = steps.contains { $0.string("space") == "image" }
        if !Self.startsUnbound(plan) {
            do {
                // A hidden window has no current geometry to check. Never unpark
                // or switch Spaces to investigate a stale picture.
                let keyboardOnly = steps.allSatisfy { ["type", "key"].contains($0.string("do")) && $0["target"] == nil }
                bound = try bind(plan["target"] as? String, bringForward: !usesPicture, keyboardOnly: keyboardOnly,
                                 allowed: { [gate] in gate.isRunning })
            }
            catch let failure as Failure {
                let status = ["foveo_ui", "system_security", "browser_window", "password_manager"].contains(failure.code) ? "denied" : "error"
                return complete(finish(status, failure.code, context: Self.reasonText[failure.code]))
            }
        }
        // The hub approved one window (or none). Never run anywhere else.
        if let approved = command["binding"] as? JSONObject {
            let window = approved["window"] as? Int
            if window != bound.map({ Int($0.id) }) { return complete(finish("error", "window_changed")) }
        }
        let startWindow = bound?.id
        let approved = command["binding"] as? JSONObject
        var approvedSize: CGSize?
        if let w = approved?["width"] as? Int, let h = approved?["height"] as? Int { approvedSize = CGSize(width: w, height: h) }
        // Freeze at admission, never refresh a running plan from a later look.
        let initial = bound.flatMap { observed[$0.id]?.matching($0) }
        // Freeze the exact sheet and field the last look addressed. An unexpected
        // dialog appearing during the plan never becomes a keyboard destination.
        // If that sheet disappeared or stopped responding, do not redirect
        // untargeted input into the document. A fresh semantic look can rebind.
        bound?.panel = initial?.panel
        var layout = bound.flatMap { initial?.size ?? approvedSize ?? windowFrame($0)?.size }
        var planImage = initial?.picture?.map
        func resized(_ window: Bound) -> Bool {
            guard let size = windowFrame(window)?.size else { return true }
            return size != layout || (approvedSize != nil && size != approvedSize)
        }

        // Validate every picture point before the first edit, including stroke
        // interiors. Recheck geometry again at dispatch and after approvals.
        var opened = false
        for (index, step) in steps.enumerated() {
            if step.string("do") == "open" { opened = true }
            guard step.string("space") == "image" else { continue }
            let reason: String
            let detail: String
            if opened || planImage == nil || (approved?["image_id"] != nil && approved?.string("image_id") != initial?.picture?.id) {
                reason = "not_supported"
                detail = "Get a fresh look or proof picture of this window before pointing at pixels."
            } else if let bound, !resized(bound), let frame = windowFrame(bound) {
                if Self.imagePoints(step).allSatisfy({ x, y in
                    mapPoint(x, y, space: "image", bound: bound, frame: frame, captured: .some(planImage)) != nil
                }) { continue }
                reason = "out_of_bounds"
                detail = "A point is outside the picture."
            } else {
                reason = "window_resized"
                detail = "The window size changed. Look again before pointing."
            }
            results[index] = ["i": index + 1, "status": "failed", "reason": reason]
            stop = ("stopped", reason, detail + " Nothing ran.", [])
            break
        }

        if stop == nil, let bound {
            noteUse(bound)
            // Avoid a tiler reflow during pointer work.
            if gate.isRunning, !steps.contains(where: Self.usesCoordinates) { tidyDesktop(keep: bound) }
        }
        let hotkey = liveInput
        if hotkey { DispatchQueue.main.async { HandsStopHotKey.register { [weak self] in self?.hotkeyStop() } } }
        defer {
            if hotkey { DispatchQueue.main.async { HandsStopHotKey.unregister() } }
        }
        var settle = bound.map { HandsSettle(pid: $0.pid) }
        if !gate.isPaused { acting(intent, "Getting ready", 1, of: steps.count) }
        let before = plan.string("finish") == "diff" ? bound.map { outline($0, maxChars: 6000).text } ?? "" : ""

        /// Where the plan stopped, for a compact failure context: the control, the ref it named, and what was near.
        var stopNode: HandsNode?
        var stopRef: String?
        var stopNear = [JSONObject]()
        /// What the person (or the decider) already allowed, by step: a Pause before that step ran never asks
        /// again about the same action, but a step that now resolves to something else asks afresh.
        struct Grant: Equatable {
            let action: String
            let element: HandsRefs.AXElementKey?
        }
        var allowed = [Int: (grant: Grant, input: Int64, page: ApprovalPage?)]()
        var appInput = [Int: Int64]()
        /// Steps whose effect Foveo could not confirm (unverified or sent), shown with the next question asked.
        var unverified = [Int]()
        /// Where the plan last left keyboard focus (fill, type, focus, key), and a selection it made itself.
        var focusIntent: AXUIElement?
        var destinations = [Int: KeyboardDestination]()
        var calculations = [Int: (input: String, display: [String])]()
        var waitingForEditor = false
        var returnRow: AXUIElement?
        var finderSelection: FinderItem?
        var planSelection: SelectionMark?
        /// Menus the plan's own steps opened, by step; the last step that opened one; and, by step, the item a
        /// menu choice approved the step before.
        var menuOpenedBy = [Int: AXUIElement]()
        var menuOpener: MenuOpener?
        var menuChosen = [Int: String]()
        /// A step closed the plan's window on purpose: later steps need an open or another target.
        var closedWindow = false
        if let bound { menuWatch.watch(bound.pid) }
        defer {
            if let bound { rememberMenuOwner(bound) }
            menuWatch.stop()
        }

        while stop == nil, cursor < steps.count {
            guard holdWhilePaused() else { break }
            if gate.isStopped { break }
            let index = cursor
            let n = index + 1
            let step = steps[index]
            let verb = step.string("do")
            stateLock.withLock {
                stepImageMap = nil
                stepSelection = planSelection
            }

            if var current = bound {
                // The binding is re-checked before every step.
                let window = current.window, id = current.id
                let title: String?? = Self.onOwner(current.pid) {
                    HandsAX.string(window, kAXRoleAttribute) == nil || HandsAX.windowID(window) != id ? nil : .some(HandsAX.string(window, kAXTitleAttribute))
                }
                guard let title else {
                    let closed = HandsWindows.presence(id, pid: current.pid) == false
                    if closed { desktop.tombstone(id) }
                    let reason = closed ? "window_closed" : "app_not_responding"
                    results[index] = ["i": n, "status": "failed", "reason": reason]
                    stop = ("error", reason, nil, [])
                    break
                }
                current.title = title ?? current.title
                bound = current
                if let hard = HandsGuard.stop(pid: current.pid, window: current.id, title: current.title, chromeHands: chromeHands) {
                    stop = ("denied", hard.rawValue, nil, [])
                    break
                }
            } else if Self.needsWindow(step) {
                results[index] = ["i": n, "status": "failed"]
                stop = ("stopped", "no_window", nil, [])
                break
            }
            // Ask-first apps (terminals, System Settings, messaging and mail): before any step
            // uses the window, also after a Pause or an open that moved the plan. Allowed once, asked never again.
            if let current = bound {
                switch allowApp(current.app, bundle: current.bundle, planId: planId, step: n, verb: verb, intent: intent,
                                opened: current.id != startWindow, unverified: unverified) {
                case .allowed: break
                case .granted(let stamp): appInput[n] = appInput[n] ?? stamp
                case .paused: continue
                case .refused(let status, let reason):
                    stop = (status, reason, nil, [])
                }
                if stop != nil { break }
            }
            // A new plan may deliberately switch away from a different app.
            // Never chase focus after a pause, approval or human switch.
            // Reading first doesn't consume an explicit window switch. Do it
            // before the first edit, including a selection or a multiline fill.
            if index == firstAction, !attemptedSwitch, let bound,
               ["key", "type", "menu", "focus"].contains(verb)
                || (plan.string("target") == "window:\(bound.id)" && needsKeyboard)
                || (Self.webBrowsers.contains(bound.bundle) && (verb == "select" || Self.pagesDocument(step))),
               bound.panel == nil, !hasFinderEditor(bound),
               let source = initialWindow, !source.same(as: ReturnWindow(bound)),
               source.pid == bound.pid || plan.string("target") == "window:\(bound.id)",
               !isFront(ReturnWindow(bound)) {
                // A window number shared by two different AX objects is
                // not permission to switch between them.
                if source.pid == bound.pid, source.id == bound.id {
                    stop = ("stopped", "focus_elsewhere",
                            "The focused window and the listed window have different identities. Nothing was sent.", [])
                    break
                }
                attemptedSwitch = true
                guard (tapOn || labWindowFocus), transfer(from: source, to: ReturnWindow(bound), allowed: {
                    self.gate.isRunning && self.gate.observe().pauses == initialPauses &&
                    self.gate.inputStamp == initialInput && !self.gate.recentInput &&
                    self.stateLock.withLock { self.planEnds == self.ends }
                }) else {
                    stop = ("stopped", "focus_elsewhere",
                            focusFailure(bound, "The starting window changed or the switch could not be verified. No input was sent.").detail, [])
                    break
                }
            }
            if Self.typing.contains(verb) || verb == "fill" || verb == "menu", HandsGuard.secureInputOn {
                stop = ("stopped", "secure_input", nil, [])
                handback = true
                break
            }

            // open: every check before anyone is asked anything, and before anything opens.
            var opening: HandsApps.Found?
            if verb == "open" {
                if let query = step["app"] as? String {
                    guard let found = opener.find(query) else {
                        results[index] = ["i": n, "status": "failed"]
                        stop = ("stopped", "app_not_found", "No app called \"\(HandsAX.clean(query, 60))\" on this Mac.", [])
                        break
                    }
                    if let hard = HandsGuard.stop(app: found.bundle) {
                        stop = ("denied", hard.rawValue, nil, [])
                        break
                    }
                    if deniedApp(found, query: query) {
                        stop = ("denied", "denied_app", nil, [])
                        break
                    }
                    opening = found
                } else {
                    guard Self.openable(step.string("url")), let url = URL(string: step.string("url")) else {
                        stop = ("denied", "blocked_url", nil, [])
                        break
                    }
                    // The browser that would open it answers to the same rules as an app the plan names.
                    guard let browser = opener.handler(url) else {
                        results[index] = ["i": n, "status": "failed"]
                        stop = ("stopped", "app_not_found", "No app on this Mac opens web addresses.", [])
                        break
                    }
                    if let hard = HandsGuard.stop(app: browser.bundle) {
                        stop = ("denied", hard.rawValue, nil, [])
                        break
                    }
                    if deniedApp(browser, query: browser.name) {
                        stop = ("denied", "denied_app", nil, [])
                        break
                    }
                    opening = browser
                }
                if let opening {
                    switch allowApp(opening.name, bundle: opening.bundle, planId: planId, step: n, verb: verb, intent: intent, unverified: unverified) {
                    case .allowed: break
                    case .granted(let stamp): appInput[n] = appInput[n] ?? stamp
                    case .paused: continue
                    case .refused(let status, let reason):
                        stop = (status, reason, nil, [])
                    }
                    if stop != nil { break }
                }
            }

            // Resolve the target now, at the moment the step runs.
            var node: HandsNode?
            var name: String?
            var refNow: String?
            if verb == "menu", let bound {
                switch Self.onOwner(bound.pid, { HandsApplicationMenu.item(pid: bound.pid, step: step) }) {
                case .success(let item): node = item; name = item.name
                case .failure(let failure):
                    results[index] = ["i": n, "status": "failed", "reason": failure.code]
                    stop = ("stopped", failure.code, "Check the exact, enabled menu path with hands_look and menu_path.", [])
                }
                if stop != nil { break }
            }
            if let bound, let target = step["target"] as? JSONObject {
                switch resolve(target, in: bound, includeOffscreen: searchesOffscreen(step, in: bound)) {
                case .failed(let reason, let candidates):
                    var entry: JSONObject = ["i": n, "status": "failed", "reason": reason]
                    var detail: String?
                    if reason == "not_found" {
                        let miss = Self.onOwner(bound.pid) { nearNow(target, in: bound) }
                        if let wanted = miss.wanted { entry["wanted"] = wanted }
                        if !miss.near.isEmpty { entry["near"] = miss.near }
                        stopNear = miss.near
                    } else if reason == "stale_ref", let ref = target["ref"] as? String {
                        detail = Self.onOwner(bound.pid) { renamedNow(ref, in: bound) }
                        stopRef = ref
                    }
                    results[index] = entry
                    stop = ("stopped", reason, detail, candidates)
                case .node(let found, let ref):
                    node = found
                    name = found.name
                    if let named = target["ref"] as? String, ref != named { refNow = ref }
                }
                if stop != nil { break }
                if node?.secure == true, Self.typing.contains(verb) || verb == "focus" {
                    stop = ("stopped", "secure_field", nil, [])
                    handback = true
                    break
                }
            }
            // A point can land on Send or Pay as surely as a ref can: the control under it is classified too.
            var pointerAt: PointerRead?
            if Self.pointerVerbs.contains(verb), let bound {
                if Self.usesCoordinates(step), resized(bound) {
                    results[index] = ["i": n, "status": "failed", "reason": "window_resized"]
                    stop = ("stopped", "window_resized", nil, [])
                    break
                }
                // One picture's map for the whole step: read, any recheck after an Allow, and the gesture itself.
                let captured = stateLock.withLock { () -> HandsShot.ImageMap?? in
                    stepImageMap = .some(planImage)
                    return stepImageMap
                }
                let read = pointerRead(step, bound: bound, bringForward: true, captured: captured)
                pointerAt = read
                pointerFrame = read.frame
                pointerSignature = read.signature
                if let control = read.submit {
                    name = control
                }
            }
            if let bound, verb == "key" || verb == "type" || verb == "menu" {
                gate.backgroundWork(in: nil)
                if gate.recentInput, gate.pauseByYou(.key) { continue }
                guard gate.isRunning else { continue }
                let issue: Outcome? = Self.onOwner(bound.pid) {
                    if let input = HandsCalculator.input(step, in: bound) {
                        guard focusIntent == nil, let pad = initialKeypad(bound) else {
                            return focusFailure(bound, "Check the Calculator window and its keypad before continuing.")
                        }
                        // Reject an unsupported suffix before the first press.
                        guard (1...32).contains(input.utf8.count), Set(input).allSatisfy({ pad.button($0, in: bound) != nil }) else {
                            return Outcome(status: "failed", stop: "not_supported",
                                           detail: "Use up to 32 digits or operations with matching Calculator buttons. Nothing was entered.")
                        }
                        if let previous = calculations[n], previous.display != pad.display {
                            return Outcome(status: "failed", stop: "target_changed")
                        }
                        calculations[n] = (input, pad.display)
                        return nil
                    }
                    guard let focused = keyboardFocus(bound, matching: node == nil || verb == "menu" ? focusIntent : nil,
                                                      afterReturn: waitingForEditor && gate.observe().pauses == initialPauses ? returnRow : nil) else {
                        if step.string("key") != "Escape", let menu = keyboardMenu(bound) { return menu }
                        return focusFailure(bound, "The keyboard destination changed before the step. Check which field is active.")
                    }
                    if verb == "menu", let node {
                        guard let editor = HandsAX.node(focused), !editor.secure, !HandsGuard.secureInputOn else {
                            return Outcome(status: "not_run", stop: "secure_field")
                        }
                        let range = Self.selectedRange(focused)
                        if let previous = destinations[n] {
                            guard CFEqual(previous.focused, focused), previous.range == range else { return focusFailure(bound) }
                            guard CFEqual(previous.target, node.element) else { return Outcome(status: "failed", stop: "target_changed") }
                        } else {
                            destinations[n] = KeyboardDestination(focused: focused, target: node.element, range: range)
                        }
                        return nil
                    }
                    let target = node?.element ?? focused
                    guard owns(target, in: bound) else { return focusFailure(bound) }
                    if HandsAX.node(target)?.secure == true { return Outcome(status: "not_run", stop: "secure_field") }
                    let selectAll = HandsKeys.selects(step.string("key")) && HandsKeys.split(step.string("key")).base.lowercased() == "a"
                    if (selectAll && waitingForEditor) || (verb == "type" && returnRow != nil)
                        || ((selectAll || verb == "type") && bound.bundle == "com.apple.finder") {
                        guard let role = HandsAX.node(target)?.role, ["textbox", "searchbox", "combobox"].contains(role) else {
                            return focusFailure(bound, "The editor is not ready. Check the focused field before selecting or typing.")
                        }
                    }
                    if let blocked = selectionGuard(step, element: target, selection: planSelection) {
                        return Outcome(status: "failed", stop: blocked.reason, detail: blocked.detail)
                    }
                    let range = Self.selectedRange(target)
                    let key = step.string("key")
                    let duplicate = bound.bundle == "com.apple.finder" && HandsRules.chord(key) == HandsRules.chord("Meta+d")
                    let row = key == "Enter" || duplicate ? Self.selectedRow(target) : nil
                    var item: FinderItem?
                    if duplicate || (key == "Enter" && bound.bundle == "com.apple.finder" && HandsAX.node(target)?.role != "textbox") {
                        guard let row, let selected = finderSelection ?? FinderItem.read(row, in: bound),
                              selected.selected(in: bound), CFEqual(selected.row, row), CFEqual(selected.list, target) else {
                            return focusFailure(bound, "Select exactly one Finder item and check its name before continuing.")
                        }
                        item = selected
                    }
                    if let previous = destinations[n] {
                        guard previous.row == row else { return focusFailure(bound, "The selected item changed before Return.") }
                        guard CFEqual(previous.focused, focused), CFEqual(previous.target, target), previous.range == range else {
                            return focusFailure(bound, "The field or selection changed while the step was waiting.")
                        }
                    } else {
                        var destination = KeyboardDestination(focused: focused, target: target, range: range, row: row, item: item)
                        if let panel = bound.panel, panel.routesFolderKey(key) {
                            guard tapOn, HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, panel.location ?? panel.sheet) }) == true else {
                                return focusFailure(bound, "Check the active Save panel before navigating.")
                            }
                            var folder: String?
                            if panel.location != nil {
                                guard let path = Self.readBack(panel.field), !path.isEmpty else {
                                    return focusFailure(bound, "Check the path in Go to Folder before pressing Return.")
                                }
                                folder = path
                            }
                            destination.panelShortcut = (initialInput, initialPauses, folder)
                        }
                        destinations[n] = destination
                    }
                    return nil
                }
                if let issue, let reason = issue.stop {
                    blockedByMenu = issue.blockedByMenu
                    results[index] = ["i": n, "status": "failed", "reason": reason]
                    stop = ("stopped", reason, issue.detail, [])
                    handback = reason == "secure_field"
                    break
                }
            }
            // Return sends only where it lands on a composer or a Send default button: read that now.
            var returnWhy: String?
            if verb == "key", HandsRules.isSubmitKey(step.string("key")), let bound {
                returnWhy = Self.onOwner(bound.pid) {
                    HandsReturnContext.read(pid: bound.pid, window: bound.window, target: node?.element, bundle: bound.bundle).why
                }
            }
            // A step that opens a menu, followed by one that chooses Delete in it by name: ask now, before the menu
            // opens, about both. A menu closes while the pill asks, so asking at the item would find it gone.
            var menuChoice: String?
            if approval == "builtin", index + 1 < steps.count, Self.opensMenu(step, node) {
                let next = steps[index + 1]
                let label = HandsRules.targetLabel(next)
                if HandsRules.submitWordVerbs.contains(next.string("do")), let target = next["target"] as? JSONObject, target["ref"] == nil,
                   HandsRules.words(label).contains(where: HandsRules.submitWords.contains) {
                    menuChoice = label
                }
            }
            // The item a menu choice approved at the step before runs without asking again, but only if it is that
            // item, in the menu that step opened.
            var preApproved = false
            if let expected = menuChosen[n], let node, let bound, node.axRole == "AXMenuItem",
               HandsText.key(node.name).contains(HandsText.key(expected)), let menu = menuOpenedBy[n - 1] {
                preApproved = Self.onOwner(bound.pid) { HandsAX.isInside(node.element, menu) }
            }
            let resolvedTier = verb == "menu" ? bound.map { menuTier(step, in: $0) } ?? "submit" : tier(step, node)
            let lateSubmit = (node != nil && resolvedTier == "submit" || pointerAt?.submit != nil || returnWhy != nil) && !ask.contains(n) && !preApproved

            // Send, delete, pay: ask first, saying which step, what it would do and why.
            let asks = (ask.contains(n) || lateSubmit || menuChoice != nil) && !preApproved
            let appName = bound?.app ?? opening?.name ?? "this Mac"
            var what = asks ? askWhat(step, name, app: appName) : ""
            var why = asks ? askWhy(step, node, pointerSubmit: pointerAt?.submit, returnWhy: returnWhy, hubAsked: ask.contains(n)) : ""
            if let menuChoice, asks {
                what = "open the menu and choose \"\(HandsAX.clean(menuChoice, 40))\" in \(appName)"
                why = "This choice needs your permission. Foveo will open the menu only after you allow it."
            }
            let action = Self.approvalKey(what: what, why: why, fingerprint: node?.fingerprint ?? pointerAt.map { $0.signature.joined(separator: ",") },
                                          window: bound?.id)
            // Asked now (by the pill or a decider) and allowed: the step is checked again before it acts.
            var askedNow = false
            /// An item of an open menu Foveo closed itself to ask: on Allow, opened again and pressed by name.
            var closedMenuItem: String?
            let approvalTarget = node?.element ?? pointerAt?.hits.first?.node?.element ?? destinations[n]?.target
            let grant = Grant(action: action, element: approvalTarget.map { .init(element: $0) })
            if asks, allowed[n]?.grant != grant {
                let input = gate.inputStamp
                let page: ApprovalPage?
                if let bound, Self.webBrowsers.contains(bound.bundle) || isChromium(bound.pid), let approvalTarget,
                   pointerAt?.hits.first?.inMenu != true, node?.axRole != "AXMenuItem" {
                    page = Self.onOwner(bound.pid) {
                        ApprovalPage.read(approvalTarget, in: bound.window, verb: verb)
                    }
                } else {
                    page = nil
                }
                var about: JSONObject = ["what": HandsAX.cap(what), "why": HandsAX.cap(why)]
                if !unverified.isEmpty { about["unverified_before"] = unverified }
                let deadline = nextDeadline()
                let decision = approval == "builtin" || lateSubmit
                    ? requestDecision(planId: planId, step: n, verb: verb, about: about, deadline: deadline) : "ask_human"
                if gate.isStopped { break }
                if decision == "timeout" || decision == "deny" {
                    stop = ("denied", decision == "timeout" ? "timeout" : "denied", nil, [])
                    break
                }
                if decision != "ask_human" { askedNow = true }
                if decision == "ask_human" {
                    // A click on an item of an open menu: the menu would close while the pill asks. Foveo closes it
                    // itself and says so, and on Allow opens it again the way the plan did and presses that item.
                    var note = why
                    if verb == "click_at", let bound, let opener = menuOpener, let hit = pointerAt?.hits.first, hit.inMenu,
                       let menu = hit.menu, CFEqual(menu, opener.menu),
                       let item = hit.node, item.axRole == "AXMenuItem", !item.name.isEmpty {
                        closeMenu(menu, bound: bound)
                        closedMenuItem = item.name
                        note = "Foveo closed the menu to ask you. " + why
                    }
                    // Listening for the answer before anyone hears the question, so none is ever lost.
                    guard let focus = askForApproval() else { continue }
                    let question = mailbox.beginAsk()
                    var asking: JSONObject = ["kind": "step.asking", "plan_id": planId, "step": n, "do": verb]
                    if closedMenuItem != nil { asking["why"] = HandsAX.cap(note) }
                    sink?.event(asking.merging(about) { a, _ in a })
                    report(.asking(HandsAsking(intent: intent, what: what, why: why, headsUp: Self.headsUp(unverified), menuClosed: closedMenuItem != nil,
                                               progress: "\(n)/\(steps.count)", target: node?.frame.map(Self.cocoa),
                                               deadline: deadline, questionID: question)))
                    let answer = pillAnswer(planId: planId, step: n, deadline: deadline)
                    if answer == "timeout" { stop = ("denied", "timeout", nil, []); break }
                    if answer == "stop" || gate.isStopped {
                        if !gate.isStopped { gate.stop(byYou: true, .pill) }
                        stop = ("stopped_by_user", "stopped_by_user", nil, [])
                        break
                    }
                    if closedMenuItem != nil, answer == "paused" || gate.isPaused {
                        // The menu Foveo closed is not there to come back to after a pause.
                        results[index] = ["i": n, "status": "failed", "reason": "target_changed"]
                        stop = ("stopped", "target_changed", "Foveo closed the menu to ask, and the plan was paused before it could open it again.", [])
                        break
                    }
                    // Pause decides nothing. An answer received first remains
                    // valid for this exact control, subject to all the same
                    // focus, page and state checks before dispatch.
                    if answer == "paused" { continue }
                    if answer == "allow" {
                        if let reason = approvalFailure(focus, resume: bound != nil) {
                            results[index] = ["i": n, "status": "failed", "reason": reason]
                            stop = ("stopped", reason, nil, [])
                            break
                        }
                        askedNow = true
                    }
                    if answer == "skip" {
                        results[index] = ["i": n, "status": "not_run", "reason": "skipped_by_user"]
                        cursor += 1
                        acting(intent, "Skipped step \(n)", n, of: steps.count)
                        continue
                    }
                }
                if askedNow { allowed[n] = (grant, input, page) }
            }
            if let menuChoice, allowed[n]?.grant == grant { menuChosen[n + 1] = menuChoice }
            if closedMenuItem != nil, !gate.isRunning {
                results[index] = ["i": n, "status": "failed", "reason": "target_changed"]
                stop = ("stopped", "target_changed", "Foveo closed the menu to ask, and the plan was paused before it could open it again.", [])
                break
            }
            guard gate.isRunning else { continue }
            // After an Allow the step acts only on what was approved: found again now, it must be the same control,
            // or for a pointer step the same thing under every point in a window that has not moved.
            if let bound, Self.usesCoordinates(step), resized(bound) {
                results[index] = ["i": n, "status": "failed", "reason": "window_resized"]
                stop = ("stopped", "window_resized", nil, [])
                break
            }
            if askedNow, closedMenuItem == nil, let bound {
                var changed = false
                if Self.pointerVerbs.contains(verb) {
                    changed = pointerRead(step, bound: bound, bringForward: false, captured: stateLock.withLock { stepImageMap }).signature
                        != pointerAt?.signature
                } else if let target = step["target"] as? JSONObject {
                    switch resolve(target, in: bound, includeOffscreen: searchesOffscreen(step, in: bound)) {
                    case .node(let found, _):
                        changed = found.fingerprint != node?.fingerprint ||
                            (allowed[n]?.page?.permitsRedraw != true && node.map { !CFEqual($0.element, found.element) } == true)
                        if !changed { node = found }
                    case .failed: changed = true
                    }
                }
                if changed {
                    results[index] = ["i": n, "status": "failed", "reason": "target_changed"]
                    stop = ("stopped", "target_changed", "The approved control changed or was replaced. Nothing was sent.", [])
                    break
                }
            }

            // A scroll over what this step acts in is the person taking over; one in another app is not.
            if let bound {
                gate.setScrollZones(scrollZones(bound))
                let background = ["wait", "assert", "press", "toggle", "scroll", "fill"].contains(verb)
                gate.backgroundWork(in: background ? bound.pid : nil)
                // A background step can finish while the person works elsewhere. Do not follow it
                // with pointer, focus or keyboard work until they explicitly give the Mac back.
                if !background, gate.recentInput, gate.pauseByYou(.pointer) { continue }
            } else {
                gate.backgroundWork(in: nil)
                if verb == "open", gate.recentInput, gate.pauseByYou(.pointer) { continue }
            }
            sink?.event(["kind": "step.started", "plan_id": planId, "step": n, "do": verb])
            // A Stop or Pause may have landed while that was in flight: nothing is dispatched after it.
            guard gate.isRunning else { continue }
            let pointer = Self.pointerVerbs.contains(verb)
            let frame = node?.frame.map(Self.cocoa) ?? (pointer ? bound.flatMap(windowFrame).map(Self.cocoa) : nil)
            let description = label(step, name ?? opening?.name)
            let change = ["fill", "type", "open", "press", "toggle", "select", "menu"].contains(verb)
                || (verb == "key" && !["escape", "esc"].contains(step.string("key").lowercased()))
            acting(intent, description, n, of: steps.count, target: frame,
                   note: pointer ? "Foveo is using the pointer" : nil, change: change ? description : nil)
            guard dwell(Self.dwell(pace: pace)) else { continue }
            if let bound, Self.usesCoordinates(step), resized(bound) {
                results[index] = ["i": n, "status": "failed", "reason": "window_resized"]
                stop = ("stopped", "window_resized", nil, [])
                break
            }
            // The input history belongs to this grant even across a pause.
            // Recheck after the dwell and at dispatch after any reveal or focus wait.
            let stamps = [appInput[n], allowed[n]?.input].compactMap { $0 }
            let page = allowed[n]?.page
            // The bar may dwell longer than a render cycle. The permission
            // stays fixed even if the live button changes again after this lookup.
            let approvedButton: ApprovedButton?
            if page?.permitsRedraw == true {
                guard let bound, let target = step["target"] as? JSONObject,
                      case .node(let fresh, _) = resolve(target, in: bound, includeOffscreen: true),
                      fresh.fingerprint == node?.fingerprint, fresh.enabled, !fresh.secure else {
                    results[index] = ["i": n, "status": "failed", "reason": "target_changed"]
                    stop = ("stopped", "target_changed", "The approved button could not be verified.", [])
                    break
                }
                node = fresh
                approvedButton = ApprovedButton(target: target, current: fresh)
            } else {
                approvedButton = nil
            }
            let dispatchTarget = node?.element ?? approvalTarget
            let dispatchInput = gate.inputStamp
            let dispatchPauses = gate.observe().pauses
            let checkApproval: () -> Outcome? = { [gate, bound] in
                guard !stamps.isEmpty else { return nil }
                func interrupted() -> Bool {
                    let state = gate.observe()
                    let input = gate.inputStamp
                    return state.state != .running || state.pauses != dispatchPauses || stamps.contains { $0 != input }
                }
                if interrupted() { return Outcome(status: "failed", stop: "input_during_approval") }
                if let page {
                    guard let bound, let approvalTarget = dispatchTarget,
                          Self.onOwner(bound.pid, {
                              self.matchesApproval(page, target: approvalTarget, button: approvedButton, in: bound, verb: verb)
                          }) else {
                        return Outcome(status: "failed", stop: "target_changed",
                                       detail: "The approved page or form changed or could not be verified.")
                    }
                }
                if interrupted() { return Outcome(status: "failed", stop: "input_during_approval") }
                return nil
            }
            if let failure = checkApproval(), let reason = failure.stop {
                results[index] = ["i": n, "status": "failed", "reason": reason]
                stop = ("stopped", reason, failure.detail, [])
                break
            }
            // An exact inline check can observe a delayed effect after the
            // initial settle. Pin the field and require a transition, so an
            // already-true assertion can never turn dispatch into proof.
            let expectedChange: (element: AXUIElement, fingerprint: String)? = {
                guard verb == "press", let bound, let expect = step["expect"] as? JSONObject,
                      expect.string("match") == "exact", let wanted = expect["value"] as? String,
                      let target = expect["target"] as? JSONObject,
                      case .node(let field, _) = resolve(target, in: bound),
                      let old = field.valueText, !HandsText.same(old, wanted) else { return nil }
                return (field.element, field.fingerprint)
            }()
            let started = Date()
            gate.acting.value = 1
            gate.pointerInFlight.value = pointer ? 1 : 0
            let sheetsBefore = bound.map(modalCount) ?? 0
            // The app's windows before the step, so a window it brings up after closing a dialog is known as new.
            let windowsBefore = bound.map { current in Set(HandsWindows.list().filter { $0.pid == current.pid }.map(\.id)) } ?? []
            if let bound, let settle { Self.onOwner(bound.pid) { settle.begin() } }
            if let bound { menuWatch.noteStep(window: bound.id) }
            let menusBefore = Self.opensMenu(step, node) ? bound.map { current in
                Self.onOwner(current.pid) { visibleMenuCandidates(current) }
            } ?? [] : []
            guard gate.isRunning else {
                gate.acting.value = 0
                gate.pointerInFlight.value = 0
                if let bound, let settle { Self.onOwner(bound.pid) { settle.end() } }
                continue
            }
            var outcome: Outcome
            var rebound: Bound??
            if verb == "open" {
                let opened = open(step, app: step["app"] != nil ? opening : nil, checkApproval: checkApproval)
                outcome = opened.outcome
                rebound = opened.window
                if rebound == nil, outcome.interrupted {
                    // Paused or stopped before anything opened: the plan keeps its window and the step waits.
                    gate.acting.value = 0
                    gate.pointerInFlight.value = 0
                    if let bound, let settle { Self.onOwner(bound.pid) { settle.end() } }
                    continue
                }
            } else if let calculation = calculations[n], let current = bound, let settle {
                outcome = calculate(calculation.input, display: calculation.display, in: current, settle: settle, pace: pace)
            } else if let item = closedMenuItem, let current = bound, let settle, let opener = menuOpener {
                outcome = reopenAndChoose(item, bound: current, opener: opener, pace: pace, settle: settle)
            } else if let current = bound, let settle {
                // A wait and the pointer gestures keep their own thread (they reach the owner as needed), so
                // the pill stays live while they run.
                outcome = verb == "wait" || verb == "assert" || pointer
                    ? perform(step, node: node, destination: destinations[n], bound: current, pace: pace, settle: settle, checkApproval: checkApproval)
                    : Self.onOwner(current.pid) {
                        perform(step, node: node, destination: destinations[n], bound: current, pace: pace, settle: settle,
                                checkApproval: checkApproval, approvedButton: approvedButton)
                    }
            } else {
                outcome = pause(ms: step["ms"] as? Int ?? 0)
            }
            gate.acting.value = 0
            gate.pointerInFlight.value = 0
            // A check or a wait acts on nothing: one a Pause cut short runs again from the start once the plan
            // runs (a Stop ends it at the top of the loop), never counted as done.
            if outcome.interrupted, outcome.status == "not_run", gate.isPaused { continue }
            if outcome.interrupted, verb == "assert" || verb == "wait", gate.isRunning || gate.isPaused || gate.isStopped { continue }
            // A step that closed its own dialog (TextEdit's Open panel, New Document) while the same app brought
            // up a new document window: the plan carries on there instead of ending with "window closed".
            // A step meant to close its window (Meta+w, Meta+q, the Close button) that did so cleanly is done:
            // the plan has no window after it.
            var windowClosed = false
            let closing = verb != "open" && Self.closes(step, node)
            let newDocument = verb == "key" && HandsRules.chord(step.string("key")) == HandsRules.chord("Meta+n")
                || verb == "press" && node?.name == "New Document"
            if newDocument, let current = bound, outcome.status == "ok" || outcome.verification == "focus_moved",
               gate.isRunning, !gate.recentInput, gate.inputStamp == initialInput, gate.observe().pauses == initialPauses,
               let next = replacement(for: current, before: windowsBefore, timeout: 1.2),
               isFront(ReturnWindow(next)), HandsWindows.sheetElements(of: next.window).isEmpty,
               gate.inputStamp == initialInput, gate.observe().pauses == initialPauses, gate.isRunning, !gate.recentInput {
                rebound = .some(next)
                outcome = Outcome(effect: "confirmed", evidence: "window_opened")
            }
            if verb != "open", rebound == nil, outcome.stop == nil, gate.isRunning, let current = bound,
               closed(current) || (closing && outcome.evidence != "tab_closed" && closes(current, within: 0.6)) {
                if let next = replacement(for: current, before: windowsBefore, timeout: closing ? 0.3 : 1.0) {
                    rebound = .some(next)
                } else if closing {
                    windowClosed = true
                    outcome = Outcome(effect: "confirmed", evidence: "window_closed")
                }
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            if !gate.isRunning, outcome.status == "ok" || outcome.interrupted {
                // The person took over while this step was under way: its effect is honestly unknown.
                outcome.status = "unknown"
                outcome.effect = nil
                outcome.evidence = nil
                outcome.verification = nil
                outcome.stop = nil
            }
            // A step that opens a menu: the menu it opened, for the step that chooses in it.
            if outcome.status == "ok", Self.opensMenu(step, node), let current = bound {
                menuOpener = nil
                if let menu = openedMenu(in: current, before: menusBefore, control: node, timeout: 0.5) {
                    menuOpenedBy[n] = menu
                    menuOpener = MenuOpener(step: step, menu: menu, fingerprint: node?.fingerprint, pointer: pointerAt)
                    outcome.effect = "confirmed"
                    outcome.evidence = "menu_opened"
                } else {
                    outcome.effect = "unverified"
                    outcome.evidence = nil
                }
            }
            // Where the plan's keys go next, and whether a selection there is the plan's own.
            if outcome.status == "ok", let current = bound {
                if !["wait", "assert", "scroll", "hover"].contains(verb) { waitingForEditor = false; returnRow = nil }
                switch verb {
                case "press" where current.bundle == "com.apple.finder":
                    finderSelection = node.flatMap { FinderItem.read($0.element, in: current) }
                    focusIntent = nil
                    planSelection = nil
                case "fill", "type", "focus":
                    if let element = outcome.focus ?? node?.element {
                        focusIntent = element
                    }
                    planSelection = nil
                case "key":
                    let key = step.string("key")
                    focusIntent = outcome.focus
                    waitingForEditor = HandsKeys.split(key).base == "Enter"
                    returnRow = destinations[n]?.row
                    if HandsKeys.selects(key) {
                        planSelection = Self.onOwner(current.pid) {
                            guard let expected = outcome.focus, let now = keyboardFocus(current), CFEqual(now, expected) else { return nil }
                            return SelectionMark.read(now)
                        }
                    } else if HandsKeys.replacesSelection(key) || HandsKeys.types(key) {
                        planSelection = nil
                    }
                case "select_text":
                    // The plan made this selection: a key right after it may replace it.
                    if let element = node?.element {
                        focusIntent = element
                        planSelection = Self.onOwner(current.pid) { SelectionMark.read(element) }
                    }
                case "wait", "assert", "scroll", "hover": break
                default:
                    focusIntent = nil
                    planSelection = nil
                }
            }
            // After an open the plan acts in the window it brought forward (or in none, if none came).
            var newTarget: String?
            if windowClosed, let old = bound {
                if let settle { Self.onOwner(old.pid) { settle.end() } }
                desktop.tombstone(old.id)
                bound = nil
                settle = nil
                closedWindow = true
                focusIntent = nil
                planSelection = nil
            }
            if let rebound {
                if let old = bound, let settle { Self.onOwner(old.pid) { settle.end() } }
                bound = rebound
                settle = rebound.map { HandsSettle(pid: $0.pid) }
                newTarget = rebound.map { "window:\($0.id)" }
                if let next = rebound {
                    menuWatch.watch(next.pid)
                    registerOpened(next, step: step, before: windowsBefore, opening: opening)
                    recordWork(next)
                    approvedSize = nil
                    layout = observed[next.id]?.matching(next)?.size ?? windowFrame(next)?.size
                    planImage = nil // A replacement window cannot inherit the original picture.
                    if gate.isRunning { tidyDesktop(keep: next) }
                }
                focusIntent = nil
                planSelection = nil
            }
            var entry: JSONObject = ["i": n, "status": outcome.status, "ms": ms]
            if let refNow { entry["ref_now"] = refNow }
            if let effect = outcome.effect { entry["effect"] = effect }
            if outcome.effect == "confirmed", let evidence = outcome.evidence { entry["evidence"] = evidence }
            if let verification = outcome.verification { entry["verification"] = verification }
            if windowClosed { entry["closed"] = true }
            if let hit = outcome.hit ?? (pointer ? pointerAt?.hits.first?.json : nil) { entry["hit"] = hit }
            if outcome.status == "failed", let reason = outcome.stop { entry["reason"] = String(reason.prefix(64)) }
            if let newTarget { entry["target"] = newTarget }
            results[index] = entry
            if HandsRules.unconfirmed(step, result: entry, mac: true) { unverified.append(n) }
            // Emit exactly once, after any inline expectation and its pause
            // handling have settled the receipt. Never redispatch the action.
            defer {
                var finished: JSONObject = ["kind": "step.finished", "plan_id": planId, "step": n, "do": verb]
                for (key, value) in results[index] where key != "i" { finished[key] = value }
                sink?.event(finished)
            }
            if outcome.status == "ok", outcome.effect == "confirmed", let frame {
                acting(intent, description, n, of: steps.count, target: frame, ripple: verb == "press",
                       change: change ? description : nil)
            }
            if outcome.status == "unknown" {
                cursor += 1
                continue
            }
            if let reason = outcome.stop {
                blockedByMenu = outcome.blockedByMenu
                stop = ("stopped", reason, outcome.detail, [])
                stopNode = node
                if reason == "secure_field" || reason == "secure_input" { handback = true }
                break
            }
            if outcome.verification == "focus_moved", n < steps.count {
                stop = ("stopped", "focus_elsewhere", outcome.detail, [])
                break
            }
            // An app that opened may first ask the person something: the same ask-first rule as at the start.
            if rebound != nil, let next = bound, next.id != startWindow,
               case .refused(let status, let reason) = allowApp(next.app, bundle: next.bundle, planId: planId, step: n, verb: verb, intent: intent,
                                                               unverified: unverified) {
                // (A Pause here asks again before the next step touches the window.)
                stop = (status, reason, nil, [])
                break
            }
            if let expect = step["expect"] as? JSONObject, !windowClosed {
                let checkNode = node ?? (verb == "type" ? outcome.focus.flatMap { focus in
                    bound.flatMap { current in Self.onOwner(current.pid) { owns(focus, in: current) ? HandsAX.node(focus) : nil } }
                } : nil)
                var checked = bound.map { checking(expect, node: checkNode, bound: $0) } ?? ("There is no window to check.", false)
                // A pause while the check was still false is not its answer: wait for Resume and check again (the
                // step is not repeated). A Stop ends the plan as stopped, never as a failed check.
                while checked.failed != nil, checked.interrupted, let current = bound {
                    // Paused as the run loop is: Resume offered, the same nine-minute limit.
                    guard holdWhilePaused() else { break }
                    // Only a running plan reads again: stopped (or anything else) ends here.
                    guard gate.isRunning else { break }
                    checked = checking(expect, node: checkNode, bound: current)
                }
                if gate.isStopped || stop != nil { break }
                let failed = checked.failed
                if let failed {
                    results[index]["status"] = "failed"
                    results[index]["reason"] = "expect_failed"
                    stop = ("stopped", "expect_failed", failed, [])
                    stopNode = node
                    break
                }
                if let field = expectedChange, let bound, rebound == nil,
                   outcome.status == "ok", outcome.verification == nil,
                   ["unverified", "sent"].contains(entry.string("effect")),
                   let target = expect["target"] as? JSONObject, let wanted = expect["value"] as? String,
                   case .node(let fresh, _) = resolve(target, in: bound),
                   CFEqual(field.element, fresh.element), field.fingerprint == fresh.fingerprint,
                   HandsText.exact(fresh.valueText, wanted),
                   gate.isRunning, gate.observe().pauses == dispatchPauses, gate.inputStamp == dispatchInput {
                    results[index]["effect"] = "confirmed"
                    results[index]["evidence"] = "value_changed"
                    unverified.removeAll { $0 == n }
                }
            }
            if step["expect"] == nil, rebound == nil, let bound, modalCount(bound) > sheetsBefore {
                stop = ("stopped", "dialog", nil, [])
                cursor += 1
                break
            }
            cursor += 1
        }

        // No more input will be dispatched. Finish a pending takeover before the passive readback.
        if gate.isPaused { _ = holdWhilePaused() }
        // Finish: the honest result, with fresh refs where the agent needs them.
        let final: (status: String, reason: String)
        if gate.isStopped, stop == nil || stop?.reason == "stopped_by_user" {
            let byYou = gate.current == .stoppedByYou
            let why = gate.lastReason
            final = byYou ? ("stopped_by_user", why == .accessibilityRevoked ? "accessibility_revoked" : "stopped_by_user") : ("stopped", "stopped")
        } else if let stop {
            final = (stop.status, stop.reason)
        } else if !unverified.isEmpty {
            final = ("unconfirmed", "effect_unconfirmed")
        } else {
            final = ("done", "")
        }
        // An ask-first app nobody allowed is never read back to the agent.
        let live = bound.flatMap { final.reason == "app_not_responding" || gone($0) || needsAllow($0.app, bundle: $0.bundle, opened: $0.id != startWindow) ? nil : $0 }
        let moved = bound?.id != startWindow
        var context = ""
        if let stop, final.reason == stop.reason {
            // A failed value comparison must not echo the field in an
            // automatic outline, including when full failure context was requested.
            let valueCheck = ["assert_failed", "expect_failed"].contains(stop.reason) && steps.indices.contains(cursor)
                && (steps[cursor]["expect"] as? JSONObject)?["value"] != nil
            let changedAfterApproval = stop.reason == "target_changed" && allowed[cursor + 1]?.page != nil
            let intro: String
            if stop.reason == "input_during_approval", results.indices.contains(cursor), results[cursor].string("effect") == "sent" {
                intro = "Input interrupted the approved action. Check the result before continuing."
            } else if blockedByMenu { intro = "Dismiss the active menu and check the field before typing." }
            else if valueCheck { intro = "The field check failed." }
            else if changedAfterApproval { intro = "Check the page again before requesting approval." }
            else { intro = Self.reasonText[stop.reason] ?? "Stopped: \(stop.reason)." }
            var parts = [stop.detail ?? "", intro]
            if !stop.candidates.isEmpty { parts.append(stop.candidates.joined(separator: "\n")) }
            else if intro.hasSuffix("Fresh refs:") || intro.hasSuffix("these refs:") {
                if let live {
                    if plan.string("failure_context") == "full" {
                        parts.append(outline(live, maxChars: 4800).text)
                    } else {
                        let node = stopNode, ref = stopRef, near = stopNear
                        parts.append(Self.onOwner(live.pid) { compactContextNow(live, node: node, ref: ref, near: near) })
                    }
                }
            }
            context = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        } else if final.status == "stopped_by_user" {
            context = final.reason == "accessibility_revoked" ? Self.reasonText["accessibility_revoked"]! : "The person stopped the plan. Nothing after that step ran."
        } else if final.status == "stopped" {
            context = "Stopped. Nothing after that step ran."
        } else if let live, plan.string("finish") == "look" || (moved && plan.string("finish") == "diff") {
            // A plan that opened another window reports that window, not a diff against the first one.
            let find = plan["finish_find"] as? String
            let beforeRead = gate.observe()
            let input = gate.inputStamp
            let size = windowFrame(live)?.size
            let fresh = outline(live, find: find, maxChars: 4800)
            if let size, size == windowFrame(live)?.size, !gone(live),
               stateLock.withLock({ ends == planEnds }), beforeRead.state == .running,
               !gate.recentInput, gate.inputStamp == input, gate.observe() == beforeRead {
                context = (moved ? "Now in \(live.app) [window:\(live.id)].\n" : "") + fresh.text
                if fresh.partial { context += "\nThe final look was partial. Missing controls may still be present." }
            } else {
                context = "The work window or focus changed during the final look. Check again before acting."
            }
        } else if let live, plan.string("finish") == "diff" {
            let now = outline(live, maxChars: 6000).text
            let strip: (Substring) -> String = { $0.replacingOccurrences(of: #"\[g\d+:(f\d+:)?e\d+\]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
            let seen = Set(before.split(separator: "\n").map(strip))
            let added = now.split(separator: "\n").enumerated().filter { $0.offset > 0 && !seen.contains(strip($0.element)) }.map { String($0.element) }
            context = added.isEmpty ? "No new lines in the outline. Check each step’s evidence for value or selection changes." : "Changed in the window:\n" + added.prefix(40).joined(separator: "\n")
        } else if closedWindow, bound == nil {
            context = "The window closed. Open one, or name another target, to carry on."
        } else if moved, bound == nil, plan.string("finish") != "none" {
            context = "No window Foveo can use came forward. Check hands_status for targets."
        }
        if let bound, let settle { Self.onOwner(bound.pid) { settle.end() } }
        // The bar stays for the session: the agent thinks about its next plan, or the person has a turn.
        let text: String
        if final.status == "done" {
            text = "Finished: \(HandsAX.clean(intent, 60))"
        } else if final.status == "unconfirmed" {
            let numbers = unverified.map(String.init).joined(separator: ", ")
            text = "Unconfirmed. Check \(unverified.count == 1 ? "step" : "steps") \(numbers) before continuing."
            context = text + " Do not repeat uncertain actions.\n" + context
        } else if handback {
            text = "Foveo does not type passwords."
        } else {
            let why = (Self.reasonText[final.reason] ?? "").replacingOccurrences(of: " Fresh refs:", with: "").replacingOccurrences(of: " Use one of these refs:", with: "")
            text = final.status == "stopped_by_user" ? "Stopped" : (why.isEmpty ? "Stopped" : "Stopped: \(HandsAX.clean(why, 120))")
        }
        report(.planEnded(status: final.status, text: text, handback: handback))
        var reply = finish(final.status, final.reason, context: context)
        let completed = ["done", "unconfirmed"].contains(final.status)
        if plan.string("proof") == (completed ? "final" : "on_stop") {
            guard let live, !handback, gate.isRunning, !HandsGuard.secureInputOn, completed || final.status == "stopped",
                  HandsGuard.stop(pid: live.pid, window: live.id, title: live.title, chromeHands: chromeHands) == nil else {
                if let bound {
                    stateLock.withLock {
                        if ends == planEnds, observations[bound.id]?.picture?.id == observed[bound.id]?.picture?.id {
                            observations[bound.id]?.picture = nil
                        }
                    }
                }
                reply["proof_error"] = "No safe window available for a picture."
                return complete(reply)
            }
            // A concurrent look or session end wins over an in-flight capture.
            let previous = stateLock.withLock { observations[live.id]?.picture?.id }
            switch picture(live, .window) {
            case .success(let shot):
                let stable = windowFrame(live)?.size == shot.window && !HandsGuard.secureInputOn
                let accepted = stateLock.withLock { () -> Bool in
                    guard ends == planEnds, observations[live.id]?.picture?.id == previous else { return false }
                    guard stable, gate.isRunning else {
                        observations[live.id]?.picture = nil
                        return false
                    }
                    let panel = observations[live.id]?.matching(live)?.panel
                    observations[live.id] = Observation(pid: live.pid, window: live.window, size: shot.window,
                        generation: shot.map.generation, picture: Picture(map: shot.map), panel: panel)
                    return true
                }
                guard accepted else {
                    reply["proof_error"] = "Capture interrupted."
                    return complete(reply)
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
        return complete(reply)
    }
}
