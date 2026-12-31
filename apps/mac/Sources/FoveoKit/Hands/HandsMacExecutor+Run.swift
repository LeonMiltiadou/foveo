import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// Window-creation chords allowed when a regular app is frontmost with 0 open windows.
    static let windowlessKeyChords: Set<String> = Set(["Meta+n", "Meta+Shift+n", "Meta+t", "Meta+o"].map(HandsRules.chord))

    /// True when `step` can run without an existing bound window (either inherently windowless, or
    /// an app-level `menu` / window-creation chord when `hasBoundApp` is true).
    static func allowsWindowlessStep(_ step: JSONObject, hasBoundApp: Bool) -> Bool {
        if !needsWindow(step) { return true }
        guard hasBoundApp else { return false }
        switch step.string("do") {
        case "menu": return true
        case "key": return windowlessKeyChords.contains(HandsRules.chord(step.string("key")))
        default: return false
        }
    }

    /// Normalized lowercase menu paths known to create or open a window/document.
    private static let windowCreatingMenuPaths: Set<[String]> = [
        ["file", "new window"],
        ["file", "new"],
        ["file", "new document"],
        ["file", "new tab"],
        ["file", "new finder window"],
        ["file", "new browser window"],
        ["file", "new private window"],
        ["file", "new incognito window"],
        ["file", "open…"],
        ["file", "open..."],
        ["file", "open"],
    ]

    /// True when the immediately following step in the plan explicitly creates or opens a window
    /// (e.g. `key Meta+n`/`Meta+t`/`Meta+o` or `menu File > New Window`), so a windowless `open`
    /// can hand `boundApp` directly to it without racing to create a duplicate window.
    static func nextStepCreatesWindow(steps: [JSONObject], after index: Int) -> Bool {
        guard index + 1 < steps.count else { return false }
        let next = steps[index + 1]
        switch next.string("do") {
        case "key":
            return windowlessKeyChords.contains(HandsRules.chord(next.string("key")))
        case "menu":
            guard let path = next["path"] as? [String] else { return false }
            let normalized = path.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            return windowCreatingMenuPaths.contains(normalized)
        default:
            return false
        }
    }

    /// True when a successful `open` with no bound window should bind `boundApp` so a following
    /// window-creation step (`key Meta+n` or `menu`) runs cleanly without tripping `no_window`.
    /// When `open` returned `ok` with `hasBoundWindow == false`, any remaining on-screen windows
    /// (such as a transient browser helper/toast window) were already rejected as non-bindable,
    /// so `boundApp` is still populated rather than leaving both `bound` and `boundApp` nil.
    static func shouldBindWindowlessApp(
        openStatus: String,
        hasBoundWindow: Bool,
        hasRunningRegularApp: Bool,
        onScreenDocumentCount: Int = 0
    ) -> Bool {
        _ = onScreenDocumentCount
        return openStatus == "ok" && !hasBoundWindow && hasRunningRegularApp
    }

    /// True when a step mutates editable document content (so a Hands-managed window is marked
    /// dirty until a save is confirmed). Steps inside a Save sheet / modal panel or non-document
    /// fields (such as a Find searchbox or browser toolbar) never count.
    static func isContentMutatingStep(
        _ step: JSONObject,
        inEditableText: Bool,
        inPanelOrSheet: Bool,
        isNonDocumentField: Bool = false
    ) -> Bool {
        guard !inPanelOrSheet, !isNonDocumentField else { return false }
        switch step.string("do") {
        case "fill", "type":
            return true
        case "key":
            guard inEditableText else { return false }
            let raw = step.string("key")
            let chord = HandsRules.chord(raw)
            if chord == HandsRules.chord("Meta+v") || chord == HandsRules.chord("Meta+x") { return true }
            let (mods, base) = HandsKeys.split(raw)
            if mods.isEmpty {
                if ["Enter", "Return", "Backspace", "Delete", "Tab", "Space"].contains(base) { return true }
                return HandsKeys.types(raw)
            }
            if mods == ["Shift"] {
                return HandsKeys.types(raw) || ["Enter", "Return", "Backspace", "Delete", "Space"].contains(base)
            }
            return false
        default:
            return false
        }
    }

    /// True when a mutating step whose direct effect was `sent` / `unverified` should be upgraded to
    /// `confirmed` (`evidence: "expect_matched"`) because its explicit `expect` clause transitioned
    /// from unsatisfied to satisfied cleanly without takeover.
    static func shouldUpgradeEffectFromExpect(
        stepStatus: String,
        effect: String,
        verification: String?,
        stillUnverified: Bool,
        expectPreSatisfied: Bool,
        isRunning: Bool,
        pausesUnchanged: Bool,
        inputUnchanged: Bool
    ) -> Bool {
        stillUnverified
            && !expectPreSatisfied
            && stepStatus == "ok"
            && (verification == nil || verification == "dispatch_only")
            && ["unverified", "sent"].contains(effect)
            && isRunning && pausesUnchanged && inputUnchanged
    }

    /// Mutating verbs whose earlier `sent`/`unverified` step may be confirmed by a subsequent
    /// transitioning `wait` or `assert` check in the same plan.
    static let followUpCheckConfirmableVerbs: Set<String> = ["key", "menu", "press", "drag", "click_at", "stroke"]

    /// Mutating verbs whose earlier `sent`/`unverified` step may be confirmed by a subsequent
    /// verified action that opened/rebound a window or Save panel (excludes pointer gestures so
    /// an unrelated later window switch never falsely confirms a no-op drag).
    static let followUpActionConfirmableVerbs: Set<String> = ["key", "menu", "press"]

    /// Chooser / dialog confirmation button labels (e.g. Numbers Template Chooser "Create")
    /// that intentionally close the chooser window and open a replacement document window.
    static let chooserConfirmLabels: Set<String> = ["create", "choose", "open", "done", "ok"]

    static func isChooserConfirmation(_ step: JSONObject, node: HandsNode?, windowSubrole: String, isDefaultButton: Bool) -> Bool {
        guard step.string("do") == "press", let node else { return false }
        let label = node.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if chooserConfirmLabels.contains(label) { return true }
        return isDefaultButton && windowSubrole != "AXStandardWindow"
    }

    /// True when a plan starts with `open` targeting a different, non-hard-stopped app so it can
    /// cleanly escape Secure Event Input held by another app (e.g. Safari password box -> Calculator).
    static func planEscapesSecureInput(
        _ plan: JSONObject,
        holderBundle: String,
        holderApp: String,
        findApp: (String) -> HandsApps.Found?,
        findURLHandler: (URL) -> HandsApps.Found?
    ) -> Bool {
        guard let steps = plan["steps"] as? [JSONObject], let first = steps.first, first.string("do") == "open" else {
            return false
        }
        let targetApp: HandsApps.Found?
        if let query = first["app"] as? String {
            targetApp = findApp(query)
        } else if let raw = first["url"] as? String, openable(raw), let url = URL(string: raw) {
            targetApp = findURLHandler(url)
        } else {
            return false
        }
        guard let targetApp, HandsGuard.stop(app: targetApp.bundle) == nil else { return false }
        if !holderBundle.isEmpty {
            return targetApp.bundle.caseInsensitiveCompare(holderBundle) != .orderedSame
        }
        if !holderApp.isEmpty {
            return targetApp.name.caseInsensitiveCompare(holderApp) != .orderedSame
        }
        return true
    }

    func run(_ command: JSONObject) throws -> JSONObject {
        let planId = command.string("plan_id")
        let plan = command["plan"] as? JSONObject ?? [:]
        let steps = plan["steps"] as? [JSONObject] ?? []
        let ask = Set(command["ask"] as? [Int] ?? [])
        let approval = command.string("approval")
        let trustMode = effectiveTrustMode(command["trust_mode"] as? String)
        let intent = plan.string("intent")
        var results: [JSONObject] = steps.indices.map { ["i": $0 + 1, "status": "not_run"] }
        func finish(_ status: String, _ reason: String? = nil, context: String? = nil) -> JSONObject {
            var out: JSONObject = ["status": status, "steps": results, "returned": false,
                                   "return_reason": "The plan stopped before it could check the starting window."]
            if let reason, !reason.isEmpty { out["reason"] = String(reason.prefix(64)) }
            if let note = stateLock.withLock({ pendingUserNote }) { out["user_note"] = note }
            if let context, !context.isEmpty { out["context"] = String((context + "\n\n" + HandsRules.note).prefix(16000)) }
            return out
        }

        let strict = plan["background_only"] as? Bool == true
        let expires = (command["run_deadline_ms"] as? Int).map {
            ProcessInfo.processInfo.systemUptime + (Double($0) / 1000 - Date().timeIntervalSince1970)
        } ?? .infinity
        let approvedReceivers = command["receivers"] as? [String]
        if strict {
            guard let approvedReceivers, approvedReceivers.count == steps.count, !approvedReceivers.contains(""),
                  steps.allSatisfy({ ["wait", "assert", "fill", "press", "toggle", "menu"].contains($0.string("do")) }),
                  command["binding"] != nil, !Self.startsUnbound(plan) else {
                return finish("denied", "background_unavailable")
            }
        }
        // The gate first, with any Stop or Pause that arrived early, so nothing comes forward after a Stop.
        mailbox.reset()
        scopedQuestions = command["decision_timeout_ms"] != nil
        decisionTimeout = Double(command["decision_timeout_ms"] as? Int ?? 120_000) / 1000
        handoffDeadline = (command["decision_deadline_ms"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        enum PlanAdmission {
            case admitted(observed: [CGWindowID: Observation], escapingSecureInput: (pid: pid_t?, app: String, bundle: String)?, clearedStaleSecureInput: Bool)
            case pausedForSecureField
            case takenOver
            case blockedBySecureInput(owner: HandsGuard.SecureInputOwner?, fallbackApp: String)
        }
        let liveSecureStatus = secureInputProvider()
        let admission = stateLock.withLock { () -> PlanAdmission in
            var escaping: (pid: pid_t?, app: String, bundle: String)?
            var clearedStaleSecureInput = false
            switch handbackState {
            case .none:
                break
            case .secureField:
                return .pausedForSecureField
            case .secureInput(let holderPid, let holderApp, let holderBundle):
                if !liveSecureStatus.active {
                    handbackState = .none
                    clearedStaleSecureInput = true
                } else {
                    let effBundle = liveSecureStatus.owner?.bundle.isEmpty == false ? liveSecureStatus.owner!.bundle : holderBundle
                    let effApp = liveSecureStatus.owner?.app.isEmpty == false ? liveSecureStatus.owner!.app : holderApp
                    let effPid = liveSecureStatus.owner?.pid ?? holderPid
                    if Self.planEscapesSecureInput(plan, holderBundle: effBundle, holderApp: effApp,
                                                   findApp: opener.find, findURLHandler: opener.handler) {
                        escaping = (effPid, effApp, effBundle)
                    } else {
                        return .blockedBySecureInput(owner: liveSecureStatus.owner, fallbackApp: effApp)
                    }
                }
            }
            gate.handsOver = driverOnly
            guard gate.begin() else { return .takenOver }
            if holdNext.value == 1 { gate.pauseByYou(.pill) }
            current = planId
            planEnds = ends
            decidedApps.removeAll()
            runApproval = approval
            runTrustMode = trustMode
            pauseSentForPlan = nil
            pendingUserNote = nil
            return .admitted(observed: observations, escapingSecureInput: escaping, clearedStaleSecureInput: clearedStaleSecureInput)
        }
        let observed: [CGWindowID: Observation]
        var escapingSecureInput: (pid: pid_t?, app: String, bundle: String)?
        switch admission {
        case .admitted(let obs, let escaping, let clearedStaleSecureInput):
            observed = obs
            escapingSecureInput = escaping
            if clearedStaleSecureInput { report(.secureInputCleared) }
        case .pausedForSecureField:
            return finish("stopped_by_user", "paused_by_user", context: "Wait for the person to Resume or End.")
        case .takenOver:
            return finish("stopped_by_user", "taken_over", context: Self.reasonText["taken_over"])
        case .blockedBySecureInput(let owner, let fallbackApp):
            return finish("stopped", "secure_input", context: HandsGuard.secureInputDetail(owner: owner, fallbackApp: fallbackApp))
        }
        defer {
            stateLock.withLock {
                // With one lock for the gate and the tap, a session is watched exactly as long as it lasts.
                let watch = gate.handsOver && ends == planEnds
                gate.end(watch: watch)
                if !watch { takeover.stop() }
                current = nil
                pauseSentForPlan = nil
                pendingUserNote = nil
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
        var pausedAt: TimeInterval?
        /// While paused: the pill offers Resume (said once), for at most nine minutes, then carrying on. False when
        /// the pause ran out and stopped the plan.
        func holdWhilePaused() -> Bool {
            while gate.isPaused {
                if pausedAt == nil {
                    pausedAt = ProcessInfo.processInfo.systemUptime
                    paused(byYou: gate.current == .pausedByYou)
                }
                Thread.sleep(forTimeInterval: 0.03)
                if let since = pausedAt, ProcessInfo.processInfo.systemUptime >= min(since + 9 * 60, expires) {
                    let timedOut = ProcessInfo.processInfo.systemUptime >= expires
                    gate.stop(byYou: false, .agent)
                    stop = ("stopped", timedOut ? "timeout" : "pause_timeout", nil, [])
                    return false
                }
            }
            if pausedAt != nil {
                pausedAt = nil
                if gate.isRunning {
                    // Emit plan.resumed strictly before the next step.started so status never drops steps.
                    flushResumedIfNeeded(planId: planId)
                    if cursor < steps.count { acting(intent, "Carrying on", cursor + 1, of: steps.count) }
                }
            }
            return true
        }

        // A held plan waits even before binding. Bringing forward a tucked app is itself a visible action.
        guard holdWhilePaused(), !gate.isStopped else {
            let status = gate.stoppedByPerson ? "stopped_by_user" : "stopped"
            report(.planEnded(status: status, text: "Stopped", handback: false))
            return finish(status, stop?.reason ?? (gate.current == .taken ? "taken_over" : status), context: "Stopped. Nothing ran.")
        }

        // A plan on "mac" starts with no window; its open binds one. Any other plan binds now, bringing a
        // window on another Space forward first (never once a Stop or Pause has landed).
        let tapOn = liveInput && takeover.start()
        if liveInput, !tapOn { Log.app.notice("hands.tap.unavailable") }
        // Handing over depends on seeing the person's touch, and on a screen they can see.
        let nobody: (reason: String, why: HandsGate.Reason)? = !canWatch() ? ("takeover_unavailable", .unwatched)
            : asleep.value == 1 ? ("screen_locked", .sleep) : screenLocked() ? ("screen_locked", .lock) : nil
        if gate.handsOver, let (missing, why) = nobody {
            // What they do unseen could be anything, so the Mac is theirs until they resume, from the very first plan.
            gate.take(why)
            report(.planEnded(status: "denied", text: "", handback: false))
            return finish("denied", missing, context: Self.reasonText[missing])
        }
        let initialInput = gate.inputStamp
        let initialWindow = captureOrigin()
        let planOrigin = strict ? nil : capturePlanOrigin()
        let foregroundWitness = strict ? captureForegroundWitness() : nil
        let strictReadOnly = steps.allSatisfy { ["wait", "assert"].contains($0.string("do")) }
        var planStoleFocus = false
        var attemptedSwitch = false
        let firstAction = steps.firstIndex { !["wait", "assert"].contains($0.string("do")) }
        var handback = false
        var secureInputHandbackInfo: (pid: pid_t?, app: String, bundle: String, inferred: Bool)?
        stateLock.withLock {
            if ends == planEnds {
                sessionWork = nil
                mayReturn = !strict && (tapOn || labWindowFocus) && !gate.recentInput && gate.inputStamp == initialInput
            }
        }

        func strictForegroundOK(for boundWindow: Bound?) -> Bool {
            guard let witness = foregroundWitness else { return false }
            let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard let boundWindow else { return frontPID == witness.pid }
            // In-process lab harness shares `getpid()` across test windows: verify exact ReturnWindow there.
            if witness.pid == boundWindow.pid {
                guard let initialWindow else { return false }
                return (!initialWindow.same(as: ReturnWindow(boundWindow)) || strictReadOnly) && isFront(initialWindow)
            }
            return Self.witnessIntact(
                witness: witness,
                frontmostPID: frontPID,
                boundPID: boundWindow.pid,
                allowSamePID: strictReadOnly
            )
        }

        var bound: Bound?
        /// Frontmost regular app with 0 open windows (e.g. after `open Chrome` with no windows):
        /// permits app-bound `menu` and window-creation chords (`Meta+n`/`Meta+t`/`Meta+o`).
        var boundApp: (pid: pid_t, app: String, bundle: String)?

        func complete(_ reply: JSONObject) -> JSONObject {
            if strict {
                var out = reply
                let unchanged = strictForegroundOK(for: bound)
                out["returned"] = unchanged
                if unchanged { out["return_reason"] = nil }
                else { out["return_reason"] = "The foreground changed. Foveo left it alone." }
                return out
            }
            let effectiveOrigin = planOrigin.flatMap { origin in
                (bound != nil && origin.pid == bound?.pid && !planStoleFocus) ? nil : origin
            }
            let actuallyStole = planStoleFocus || (effectiveOrigin.map { !planOriginIsFront($0) } == true)
            return finishFocus(
                reply,
                handback: handback,
                initialPauses: initialPauses,
                initialInput: initialInput,
                planOrigin: effectiveOrigin,
                stoleFocus: actuallyStole,
                workAppPID: boundApp?.pid
            )
        }

        let usesPicture = steps.contains { $0.string("space") == "image" }
        if !Self.startsUnbound(plan) {
            do {
                // A hidden window has no current geometry to check. Never unpark
                // or switch Spaces to investigate a stale picture.
                let keyboardOnly = steps.allSatisfy { ["type", "key"].contains($0.string("do")) && $0["target"] == nil }
                bound = try bind(plan["target"] as? String, bringForward: !strict && !usesPicture, keyboardOnly: keyboardOnly,
                                 allowed: { [gate] in gate.isRunning })
                if !strict, let b = bound, let origin = planOrigin, origin.pid != b.pid {
                    planStoleFocus = true
                }
            }
            catch let failure as Failure {
                let status = ["foveo_ui", "system_security", "browser_window", "password_manager"].contains(failure.code) ? "denied" : "error"
                return complete(finish(status, failure.code, context: Self.reasonText[failure.code]))
            }
        } else if liveInput, let firstStep = steps.first, Self.needsWindow(firstStep),
                  Self.allowsWindowlessStep(firstStep, hasBoundApp: true),
                  let front = NSWorkspace.shared.frontmostApplication,
                  front.activationPolicy == .regular,
                  let bundle = front.bundleIdentifier,
                  HandsGuard.stop(app: bundle) == nil {
            let frontBindable = (try? openCandidates([front.processIdentifier])) ?? []
            if frontBindable.isEmpty {
                boundApp = (front.processIdentifier, front.localizedName ?? bundle, bundle)
            }
        }
        // The hub approved one window (or none). Never run anywhere else.
        if let approved = command["binding"] as? JSONObject {
            let window = approved["window"] as? Int
            if window != bound.map({ Int($0.id) }) { return complete(finish("error", "window_changed")) }
        }
        if strict {
            guard (tapOn || labWindowFocus), let bound,
                  strictForegroundOK(for: bound),
                  let previewSteps = try preview(plan, routes: true)["steps"] as? [JSONObject],
                  previewSteps.map({ $0.string("receiver_id") }) == approvedReceivers else {
                return complete(finish("denied", "background_unavailable"))
            }
            gate.setScrollZones(scrollZones(bound))
            gate.backgroundWork(in: bound.pid)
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
        if let attached = initial?.attachedSheet, let currentBound = bound {
            let stillAttached = Self.onOwner(currentBound.pid) { !attached.dismissed(currentBound) }
            let firstActionStep = steps.first { !["wait", "assert"].contains($0.string("do")) }
            let startsUntargetedKeyboard = firstActionStep.map { ["key", "type"].contains($0.string("do")) && $0["target"] == nil } ?? false
            if stillAttached || startsUntargetedKeyboard {
                bound?.attachedSheet = attached
            }
        }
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

        if !strict, stop == nil, let bound {
            noteUse(bound)
            if let wf = windowFrame(bound) {
                report(.activeWindow(HandsActiveWindow(windowID: bound.id, pid: bound.pid, app: bound.app, title: bound.title, frame: Self.cocoa(wf))))
            }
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
        let before = plan.string("finish") == "diff" ? bound.flatMap { HandsRevision(outline($0), scope: "finish") } : nil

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
        var unverifiedMeta = [Int: (input: Int64, pauses: Int64, windowID: CGWindowID?, hadPanel: Bool, unsatisfiedChecks: Set<Int>)]()
        var keyboard = PlanKeyboard()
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
            if gate.isRunning { flushResumedIfNeeded(planId: planId) }
            guard ProcessInfo.processInfo.systemUptime < expires else {
                stop = ("stopped", "timeout", nil, [])
                break
            }
            let index = cursor
            let n = index + 1
            let step = steps[index]
            let verb = step.string("do")
            stateLock.withLock {
                stepImageMap = nil
                stepSelection = keyboard.planSelection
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
            } else if !Self.allowsWindowlessStep(step, hasBoundApp: boundApp != nil) {
                results[index] = ["i": n, "status": "failed"]
                stop = ("stopped", "no_window", nil, [])
                break
            }
            // Ask-first apps (terminals, System Settings, messaging and mail): before any step
            // uses the window (or a windowless bound app), also after a Pause or an open that moved the plan.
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
            } else if let app = boundApp, Self.needsWindow(step) {
                switch allowApp(app.app, bundle: app.bundle, planId: planId, step: n, verb: verb, intent: intent,
                                opened: true, unverified: unverified) {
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
            if !strict, index == firstAction, !attemptedSwitch, let bound,
               bound.panel == nil, bound.attachedSheet == nil, !hasFinderEditor(bound),
               !isFront(ReturnWindow(bound)), needsForeground(steps, in: bound) {
                if let source = initialWindow {
                    if !source.same(as: ReturnWindow(bound)),
                       source.pid == bound.pid || plan.string("target") == "window:\(bound.id)" {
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
                } else if liveInput || labWindowFocus, plan.string("target") == "window:\(bound.id)", !HandsGuard.secureInputOn {
                    // Explicit target window when the previous foreground window was not captured (e.g. a
                    // non-standard terminal window): allow activating the requested target unless a security
                    // prompt or password manager is in front.
                    let frontBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
                    if HandsGuard.stop(app: frontBundle) == nil {
                        attemptedSwitch = true
                        let targetWindow = ReturnWindow(bound)
                        let maySwitch: () -> Bool = {
                            self.gate.isRunning && self.gate.observe().pauses == initialPauses &&
                            self.gate.inputStamp == initialInput && !self.gate.recentInput &&
                            self.stateLock.withLock { self.planEnds == self.ends }
                        }
                        let switched: Bool = {
                            guard (tapOn || labWindowFocus),
                                  bringForward(pid: bound.pid, window: bound.id, element: bound.window, restoreMinimized: false, allowed: maySwitch) else {
                                return false
                            }
                            let deadline = Date().addingTimeInterval(1.2)
                            while maySwitch() {
                                if isFront(targetWindow) { return maySwitch() }
                                if Date() >= deadline { break }
                                Thread.sleep(forTimeInterval: 0.025)
                            }
                            return false
                        }()
                        if !switched {
                            stop = ("stopped", "focus_elsewhere",
                                    focusFailure(bound, "The starting window changed or the switch could not be verified. No input was sent.").detail, [])
                            break
                        }
                    }
                }
            }
            if Self.typing.contains(verb) || verb == "fill" || verb == "menu", isSecureInputActive {
                let owner = currentSecureInputOwner()
                let inferred = owner?.inferredFromFrontmost ?? true
                let holderApp = owner?.app ?? bound?.app ?? boundApp?.app ?? "another app"
                let holderBundle = owner?.bundle ?? bound?.bundle ?? boundApp?.bundle ?? ""
                let holderPid = owner?.pid ?? bound?.pid ?? boundApp?.pid
                stop = ("stopped", "secure_input", HandsGuard.secureInputDetail(owner: owner, fallbackApp: holderApp), [])
                handback = true
                secureInputHandbackInfo = (holderPid, holderApp, holderBundle, inferred)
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
                if !strict, liveInput, NSWorkspace.shared.frontmostApplication?.processIdentifier != bound.pid {
                    let failure = focusFailure(bound, "app_not_frontmost: \(bound.app) must be frontmost before running a menu command.")
                    results[index] = ["i": n, "status": "failed", "reason": "focus_elsewhere"]
                    stop = ("stopped", "focus_elsewhere", failure.detail, [])
                    break
                }
                let lookupDeadline = attemptedSwitch ? ProcessInfo.processInfo.systemUptime + 0.25 : 0
                while true {
                    switch Self.onOwner(bound.pid, { HandsApplicationMenu.item(pid: bound.pid, step: step) }) {
                    case .success(let item):
                        node = item
                        name = item.name
                    case .failure(let failure):
                        if ["not_found", "disabled"].contains(failure.code),
                           ProcessInfo.processInfo.systemUptime < lookupDeadline,
                           gate.isRunning, !gate.recentInput {
                            Thread.sleep(forTimeInterval: 0.03)
                            continue
                        }
                        results[index] = ["i": n, "status": "failed", "reason": failure.code]
                        stop = ("stopped", failure.code, "Check the exact, enabled menu path with hands_look and menu_path.", [])
                    }
                    break
                }
                if stop != nil { break }
            } else if verb == "menu", bound == nil, let app = boundApp {
                if liveInput, NSWorkspace.shared.frontmostApplication?.processIdentifier != app.pid {
                    results[index] = ["i": n, "status": "failed", "reason": "focus_elsewhere"]
                    stop = ("stopped", "focus_elsewhere", "app_not_frontmost: \(app.app) must be frontmost before running a menu command.", [])
                    break
                }
                switch Self.onOwner(app.pid, { HandsApplicationMenu.item(pid: app.pid, step: step) }) {
                case .success(let item):
                    node = item
                    name = item.name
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
            if !strict, let bound, verb == "key" || verb == "type" || verb == "menu" {
                gate.backgroundWork(in: nil)
                if gate.recentInput, gate.pauseByYou(.key) { continue }
                guard gate.isRunning else { continue }
                let issue: Outcome? = Self.onOwner(bound.pid) {
                    prepareKeyboard(step, index: n, node: node, in: bound, keyboard: &keyboard,
                                    tapOn: tapOn, initialInput: initialInput, initialPauses: initialPauses)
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
            let promptlessBuiltin = approval == "builtin" && trustMode == "promptless"
            var menuChoice: String?
            if approval == "builtin", !promptlessBuiltin, index + 1 < steps.count, Self.opensMenu(step, node) {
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
            let resolvedTier = verb == "menu" ? bound.map { menuTier(step, in: $0, trustMode: trustMode, approval: approval) } ?? "submit" : tier(step, node)
            let lateSubmit = !promptlessBuiltin && (node != nil && resolvedTier == "submit" || pointerAt?.submit != nil || returnWhy != nil) && !ask.contains(n) && !preApproved

            // Send, delete, pay: ask first, saying which step, what it would do and why.
            let asks = (ask.contains(n) || lateSubmit || menuChoice != nil) && !preApproved
            let appName = bound?.app ?? boundApp?.app ?? opening?.name ?? "this Mac"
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
            let approvalTarget = node?.element ?? pointerAt?.hits.first?.node?.element ?? keyboard.destinations[n]?.target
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
                    let (answer, answerNote) = pillAnswerWithNote(planId: planId, step: n, deadline: deadline)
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
                        var skipped: JSONObject = ["i": n, "status": "not_run", "reason": "skipped_by_user"]
                        if let answerNote { skipped["user_note"] = answerNote }
                        results[index] = skipped
                        emitStepFinished(planId: planId, step: n, verb: verb, entry: skipped)
                        report(.stepLog(HandsStepLogItem(index: n, description: "Skipped: \(label(step, name))", status: .skipped, durationMs: 0)))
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
            let method = bound.map { delivery(step, node: node, in: $0) } ?? .foreground
            if strict, method.receiver.isEmpty || approvedReceivers?[index] != method.receiver || !strictForegroundOK(for: bound) {
                stop = ("stopped", "background_unavailable", nil, [])
                break
            }
            if let bound {
                gate.setScrollZones(scrollZones(bound))
                let background = method.route != "foreground_only"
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
            guard gate.isRunning else {
                if gate.isPaused { emitStepFinished(planId: planId, step: n, verb: verb, entry: ["status": "not_run"]) }
                continue
            }
            let pointer = Self.pointerVerbs.contains(verb)
            let boundFrame = bound.flatMap(windowFrame).map(Self.cocoa)
            if let bound, let boundFrame {
                report(.activeWindow(HandsActiveWindow(windowID: bound.id, pid: bound.pid, app: bound.app, title: bound.title, frame: boundFrame)))
            }
            let frame = node?.frame.map(Self.cocoa) ?? (pointer ? boundFrame : nil)
            let description = label(step, name ?? opening?.name)
            let change = ["fill", "type", "open", "press", "toggle", "select", "menu"].contains(verb)
                || (verb == "key" && !["escape", "esc"].contains(step.string("key").lowercased()))
            acting(intent, description, n, of: steps.count, target: frame,
                   note: pointer ? "Foveo is using the pointer" : nil, change: change ? description : nil)
            report(.stepLog(HandsStepLogItem(index: n, description: description, status: .running)))
            if let targetRect = node?.frame.map(Self.cocoa) {
                let pt = CGPoint(x: targetRect.midX, y: targetRect.midY)
                if verb == "press" {
                    emitTrail(HandsActionTrail(kind: .click(pt), label: description))
                } else if verb == "fill" || verb == "type" {
                    emitTrail(HandsActionTrail(kind: .step(pt), label: description))
                }
            }
            guard dwell(Self.stepDwell) else {
                if gate.isPaused { emitStepFinished(planId: planId, step: n, verb: verb, entry: ["status": "not_run"]) }
                continue
            }
            if let bound, Self.usesCoordinates(step), resized(bound) {
                results[index] = ["i": n, "status": "failed", "reason": "window_resized"]
                emitStepFinished(planId: planId, step: n, verb: verb, entry: results[index])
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
                    emitStepFinished(planId: planId, step: n, verb: verb, entry: results[index])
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
                guard ProcessInfo.processInfo.systemUptime < expires else { return Outcome(status: "not_run", stop: "timeout") }
                if strict {
                    guard let bound, strictForegroundOK(for: bound), gate.isRunning,
                          self.delivery(step, node: node, in: bound).receiver == method.receiver else {
                        return Outcome(status: "not_run", stop: "background_unavailable")
                    }
                }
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
                emitStepFinished(planId: planId, step: n, verb: verb, entry: results[index])
                stop = ("stopped", reason, failure.detail, [])
                break
            }
            if let bound, let settle {
                Self.onOwner(bound.pid) {
                    settle.begin(target: node?.element, window: bound.window,
                                 long: verb == "press" && node?.role == "button", expires: expires, active: { [gate] in gate.isRunning })
                }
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
            let expectPreSatisfied: Bool = {
                guard let bound, let expect = step["expect"] as? JSONObject else { return false }
                return Self.onOwner(bound.pid) { checkNow(expect, node: node, bound: bound) == nil }
            }()
            // Snapshot which later assert/wait checks in this plan are currently FALSE before this step runs.
            // Only a check that transitions from FALSE (before step k) to TRUE (at step n) can confirm step k.
            let unsatisfiedChecksBefore: Set<Int> = {
                guard let bound, verb != "wait", verb != "assert", index + 1 < steps.count else { return [] }
                var ids = Set<Int>()
                Self.onOwner(bound.pid) {
                    for later in (index + 1)..<steps.count {
                        let s = steps[later]
                        let v = s.string("do")
                        if v == "assert", let exp = s["expect"] as? JSONObject {
                            if checkNow(exp, node: nil, bound: bound) != nil { ids.insert(later + 1) }
                        } else if v == "wait" {
                            let until = s["until"] as? JSONObject
                            let gone = s["gone"] as? JSONObject
                            if let until, presenceNow(until, bound) != .present { ids.insert(later + 1) }
                            else if let gone, presenceNow(gone, bound) != .absent { ids.insert(later + 1) }
                        }
                    }
                }
                return ids
            }()
            let windowBeforeStep = bound?.id
            let hadPanelBeforeStep = bound?.panel != nil
            let attachedBeforeStep = bound?.attachedSheet
            let focusedWindowBeforeStep = bound.flatMap { current in
                Self.onOwner(current.pid) { HandsAX.focusedWindow(pid: current.pid).flatMap(HandsAX.windowID) }
            }
            let started = ProcessInfo.processInfo.systemUptime
            gate.acting.value = 1
            gate.pointerInFlight.value = pointer ? 1 : 0
            let sheetsBefore = bound.map(modalCount) ?? 0
            // The app's windows before the step, so a window it brings up after closing a dialog is known as new.
            let windowsBefore = bound.map { current in Set(HandsWindows.list().filter { $0.pid == current.pid }.map(\.id)) } ?? []
            let alertIDsBeforeStep = bound.map { current in
                HandsWindows.alertWindowIDs(
                    pid: current.pid,
                    rows: HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
                )
            }
            if let bound { menuWatch.noteStep(window: bound.id) }
            let menusBefore = Self.opensMenu(step, node) ? bound.map { current in
                Self.onOwner(current.pid) { visibleMenuCandidates(current) }
            } ?? [] : []
            guard gate.isRunning else {
                gate.acting.value = 0
                gate.pointerInFlight.value = 0
                if let bound, let settle { Self.onOwner(bound.pid) { settle.end() } }
                if gate.isPaused { emitStepFinished(planId: planId, step: n, verb: verb, entry: ["status": "not_run"]) }
                continue
            }
            var outcome: Outcome
            var rebound: Bound??
            var windowlessBefore: Set<CGWindowID>?
            if strict {
                if let current = bound, let settle {
                    if method.route == "read", verb == "wait" || verb == "assert" {
                        outcome = perform(step, node: node, destination: nil, bound: current, settle: settle, checkApproval: checkApproval)
                    } else {
                        outcome = Self.onOwner(current.pid) {
                            quietWrite(step, node: node, in: current, receiver: method.receiver, settle: settle, checkApproval: checkApproval)
                        }
                    }
                } else {
                    outcome = Outcome(status: "not_run", stop: "background_unavailable")
                }
            } else if verb == "open" {
                planStoleFocus = true
                let nextCreatesWindow = Self.nextStepCreatesWindow(steps: steps, after: index)
                let opened = open(step, app: step["app"] != nil ? opening : nil,
                                  nextStepCreatesWindow: nextCreatesWindow, checkApproval: checkApproval)
                outcome = opened.outcome
                rebound = opened.window
                if rebound == nil, outcome.interrupted {
                    // Paused or stopped before anything opened: the plan keeps its window and the step waits.
                    gate.acting.value = 0
                    gate.pointerInFlight.value = 0
                    if let bound, let settle { Self.onOwner(bound.pid) { settle.end() } }
                    if gate.isPaused { emitStepFinished(planId: planId, step: n, verb: verb, entry: ["status": "not_run"]) }
                    continue
                }
                // Escaping Secure Event Input by switching to another app: wait briefly for macOS to clear
                // Secure Event Input automatically; if a background app still holds it globally, report it honestly.
                if escapingSecureInput != nil, outcome.status == "ok" {
                    let clearDeadline = Date().addingTimeInterval(0.35)
                    while isSecureInputActive, gate.isRunning, Date() < clearDeadline {
                        Thread.sleep(forTimeInterval: 0.025)
                    }
                    if !gate.isRunning {
                        // The person paused or stopped during the wait; keep the open outcome for interruption handling.
                    } else if !isSecureInputActive {
                        stateLock.withLock {
                            if ends == planEnds { handbackState = .none }
                        }
                        escapingSecureInput = nil
                        report(.secureInputCleared)
                    } else {
                        let owner = currentSecureInputOwner()
                        let inferred = owner?.inferredFromFrontmost ?? true
                        let holderApp = owner?.app ?? escapingSecureInput?.app ?? "another app"
                        let holderBundle = owner?.bundle ?? escapingSecureInput?.bundle ?? ""
                        let holderPid = owner?.pid ?? escapingSecureInput?.pid
                        outcome = Outcome(status: "failed", stop: "secure_input",
                                          detail: HandsGuard.secureInputDetail(owner: owner, fallbackApp: holderApp))
                        secureInputHandbackInfo = (holderPid, holderApp, holderBundle, inferred)
                    }
                }
                if case .some(.none) = rebound, outcome.status == "ok", let opening {
                    let runningApp = NSRunningApplication.runningApplications(withBundleIdentifier: opening.bundle)
                        .first(where: { $0.activationPolicy == .regular && !$0.isTerminated })
                    if let runningApp {
                        if let candidate = (try? openCandidates([runningApp.processIdentifier]))?.first,
                           let next = try? bind("window:\(candidate.id)", bringForward: false) {
                            rebound = .some(next)
                        } else {
                            let appOnScreen = allWindows().filter { $0.pid == runningApp.processIdentifier && $0.onScreen }
                            let onScreenDocCount = HandsWindows.documents(appOnScreen, kinds: HandsWindows.kinds(appOnScreen)).count
                            if Self.shouldBindWindowlessApp(
                                openStatus: outcome.status,
                                hasBoundWindow: false,
                                hasRunningRegularApp: true,
                                onScreenDocumentCount: onScreenDocCount
                            ) {
                                boundApp = (runningApp.processIdentifier, opening.name, opening.bundle)
                            }
                        }
                    }
                }
            } else if bound == nil, let app = boundApp, verb == "menu" || verb == "key" {
                if liveInput, NSWorkspace.shared.frontmostApplication?.processIdentifier != app.pid {
                    let frontDeadline = Date().addingTimeInterval(0.25)
                    while gate.isRunning, !gate.recentInput,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier != app.pid,
                          Date() < frontDeadline {
                        Thread.sleep(forTimeInterval: 0.025)
                    }
                }
                let windowlessWindowError: String? = {
                    do {
                        let candidates = try openCandidates([app.pid])
                        return candidates.isEmpty ? nil : "window_changed"
                    } catch let failure as Failure {
                        return failure.code
                    } catch {
                        return nil
                    }
                }()
                if let failure = checkApproval() {
                    outcome = failure
                } else if liveInput, NSWorkspace.shared.frontmostApplication?.processIdentifier != app.pid {
                    outcome = Outcome(status: "failed", stop: "focus_elsewhere",
                                      detail: "\(app.app) is no longer frontmost.")
                } else if isSecureInputActive {
                    let owner = currentSecureInputOwner()
                    outcome = Outcome(status: "not_run", stop: "secure_input",
                                      detail: HandsGuard.secureInputDetail(owner: owner, fallbackApp: owner?.app ?? app.app))
                } else if let windowlessWindowError {
                    let detail = windowlessWindowError == "window_changed"
                        ? "\(app.app) now has a window. Look at or target it before continuing." : nil
                    outcome = Outcome(status: "failed", stop: windowlessWindowError, detail: detail)
                } else {
                    let existingNow = Set(desktop.system.windows().map(\.id))
                    windowlessBefore = existingNow
                    var dispatched = false
                    var failureOutcome: Outcome?
                    if verb == "menu", let node {
                        let result: Outcome? = Self.onOwner(app.pid) {
                            guard case .success(let fresh) = HandsApplicationMenu.item(pid: app.pid, step: step),
                                  CFEqual(fresh.element, node.element),
                                  fresh.fingerprint == node.fingerprint,
                                  fresh.enabled,
                                  gate.isRunning, !gate.recentInput, !isSecureInputActive else {
                                return Outcome(status: "failed", stop: "target_changed",
                                               detail: "The approved menu command changed or became unavailable before dispatch.")
                            }
                            if let approvalErr = checkApproval() { return approvalErr }
                            let menuAction = HandsAX.performActionResult(
                                fresh.element,
                                kAXPressAction as CFString,
                                timeout: 1.5,
                                abort: { [gate] in gate.isStopped }
                            )
                            if menuAction.aborted { return Outcome(status: "unknown", interrupted: true) }
                            dispatched = menuAction.mayHaveActed
                            return dispatched ? nil : Outcome(status: "failed", stop: "step_failed")
                        }
                        failureOutcome = result
                    } else if verb == "key" {
                        if canPost, let (code, flags) = HandsSynthetic.parse(step.string("key")),
                           let down = synthetic.key(code, down: true, flags: flags),
                           let up = synthetic.key(code, down: false, flags: flags) {
                            if let approvalErr = checkApproval() {
                                failureOutcome = approvalErr
                            } else {
                                post(down, pid: app.pid)
                                post(up, pid: app.pid)
                                dispatched = true
                            }
                        } else {
                            failureOutcome = Outcome(status: "failed", stop: liveInput ? "needs_accessibility" : "live_input_off")
                        }
                    }
                    if dispatched {
                        if let opened = try? frontWindow(of: [app.pid], before: nil, existing: existingNow, activateIfNeeded: false, timeout: 4.0) {
                            rebound = .some(opened.bound)
                            boundApp = nil
                            outcome = Outcome(effect: "confirmed", evidence: "window_opened")
                        } else {
                            outcome = Outcome(effect: "sent", verification: "dispatch_only")
                        }
                    } else {
                        outcome = failureOutcome ?? Outcome(status: "failed", stop: "step_failed")
                    }
                }
            } else if let calculation = keyboard.calculations[n], let current = bound, let settle {
                outcome = calculate(calculation.input, display: calculation.display, in: current, settle: settle)
            } else if let item = closedMenuItem, let current = bound, let settle, let opener = menuOpener {
                outcome = reopenAndChoose(item, bound: current, opener: opener, settle: settle)
            } else if let current = bound, let settle {
                // A wait and the pointer gestures keep their own thread (they reach the owner as needed), so
                // the pill stays live while they run.
                outcome = verb == "wait" || verb == "assert" || pointer
                    ? perform(step, node: node, destination: keyboard.destinations[n], bound: current, settle: settle, checkApproval: checkApproval)
                    : Self.onOwner(current.pid) {
                        perform(step, node: node, destination: keyboard.destinations[n], bound: current, settle: settle,
                                checkApproval: checkApproval, approvedButton: approvedButton)
                    }
            } else {
                outcome = pause(ms: step["ms"] as? Int ?? 0, expires: expires)
            }
            gate.acting.value = 0
            gate.pointerInFlight.value = 0
            if strict, !strictForegroundOK(for: bound) {
                if let witness = foregroundWitness, let current = bound,
                   witness.pid != current.pid, gate.isRunning,
                   gate.observe().pauses == initialPauses,
                   gate.inputStamp == initialInput, !gate.recentInput {
                    restoreForegroundWitness(witness)
                }
                outcome = Outcome(status: "failed", effect: "unverified", stop: "foreground_changed")
            }
            // A check or a wait acts on nothing: one a Pause cut short runs again from the start once the plan
            // runs (a Stop ends it at the top of the loop), never counted as done.
            if outcome.interrupted, outcome.status == "not_run", gate.isPaused {
                emitStepFinished(planId: planId, step: n, verb: verb, entry: ["status": "not_run"])
                continue
            }
            if outcome.interrupted, verb == "assert" || verb == "wait", gate.isRunning || gate.isPaused || gate.isStopped {
                if gate.isPaused { emitStepFinished(planId: planId, step: n, verb: verb, entry: ["status": "not_run"]) }
                continue
            }
            // A step that closed its own dialog (TextEdit's Open panel, New Document) while the same app brought
            // up a new document window: the plan carries on there instead of ending with "window closed".
            // A step meant to close its window (Meta+w, Meta+q, the Close button) that did so cleanly is done:
            // the plan has no window after it.
            var windowClosed = false
            let isEscapeClose = verb == "key" && step.string("key") == "Escape"
            let panelDismissed = outcome.evidence == "window_closed" && bound?.panel == nil && bound?.attachedSheet == nil
            let chooserClosing: Bool = {
                guard verb == "press", let node, let current = bound else { return false }
                return Self.onOwner(current.pid) {
                    let subrole = HandsAX.string(current.window, kAXSubroleAttribute) ?? ""
                    let defaultButton = HandsAX.related(current.window, kAXDefaultButtonAttribute)
                    let isDefault = defaultButton.map { CFEqual($0, node.element) } == true
                    return Self.isChooserConfirmation(step, node: node, windowSubrole: subrole, isDefaultButton: isDefault)
                }
            }()
            let explicitClose = verb != "open" && (Self.closes(step, node) || isEscapeClose || panelDismissed)
            let closing = explicitClose || chooserClosing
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
            // A Save/Export press that spawns a separate child modal alert (such as macOS's "already exists.
            // Do you want to replace it?" dialog) rebinds cleanly to that alert so its Replace/Cancel buttons
            // are returned immediately instead of showing a disabled Save button behind it.
            if verb == "press", rebound == nil, outcome.evidence == "sheet_opened",
               let current = bound, gate.isRunning, !gate.recentInput {
                let sheetID = current.panel.flatMap { panel in Self.onOwner(current.pid) { HandsAX.windowID(panel.sheet) } }
                let rowsNow = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
                let spawnedAlertID: CGWindowID? = {
                    if let activeID = Self.onOwner(current.pid, {
                        guard let active = HandsAX.focusedWindow(pid: current.pid),
                              HandsAX.string(active, kAXRoleAttribute) != "AXSheet" else { return nil as CGWindowID? }
                        return HandsAX.windowID(active)
                    }), activeID != current.id, activeID != sheetID,
                        activeID != focusedWindowBeforeStep, activeID != attachedBeforeStep?.windowID {
                        return activeID
                    }
                    if let before = alertIDsBeforeStep {
                        let alertHostFrame: CGRect? = Self.onOwner(current.pid) {
                            if let panel = current.panel { return HandsAX.node(panel.sheet)?.frame ?? windowFrame(current) }
                            if let attached = current.attachedSheet { return HandsAX.node(attached.sheet)?.frame ?? windowFrame(current) }
                            if hasPanelServiceCompanion(current) || isStandaloneFilePanel(current) { return windowFrame(current) }
                            return nil
                        }
                        if let found = HandsWindows.newAlertWindow(
                            pid: current.pid, boundID: current.id,
                            beforeAppIDs: before.app, beforePanelServiceIDs: before.panelService,
                            rows: rowsNow, panelFrame: alertHostFrame
                        ),
                           found.id != sheetID, found.id != attachedBeforeStep?.windowID {
                            return found.id
                        }
                    }
                    return nil
                }()
                if let alertID = spawnedAlertID, let next = try? bind("window:\(alertID)", bringForward: false) {
                    rebound = .some(next)
                }
            }
            // Cmd+Shift+G in Finder or an XPC Open/Save panel (e.g. macOS Tahoe) can open Go to Folder
            // as a sheet or separate focused floating/modal panel window. Keep Finder bound to its parent
            // window with AttachedSheet when an attached Go to Folder sheet/child dialog opens, and rebind
            // cleanly when an XPC panel opens a separate floating Go to Folder window.
            let goToShortcut = verb == "key" && HandsRules.chord(step.string("key")) == SavePanel.goToFolder
            if goToShortcut, rebound == nil, let current = bound,
               outcome.status == "ok" || outcome.verification == "focus_moved",
               gate.isRunning, !gate.recentInput {
                let separateWindowAllowed: Bool = {
                    if let panel = current.panel {
                        // Only rebind away from a SavePanel when Tahoe opened a separate non-sheet window
                        // instead of a nested AXSheet under panel.sheet.
                        return Self.onOwner(current.pid) {
                            HandsWindows.sheetElements(of: panel.sheet).isEmpty
                        }
                    }
                    return current.bundle == "com.apple.finder"
                        || Self.onOwner(current.pid) { hasPanelServiceCompanion(current) || isStandaloneFilePanel(current) }
                }()
                if separateWindowAllowed {
                    if current.panel == nil,
                       let attached = Self.onOwner(current.pid, { AttachedSheet.read(current) }),
                       (current.bundle == "com.apple.finder" || !attached.isChildWindow),
                       attachedBeforeStep.map({
                           !CFEqual($0.sheet, attached.sheet) && ($0.windowID == nil || $0.windowID != attached.windowID)
                       }) ?? true {
                        var updated = current
                        updated.attachedSheet = attached
                        bound = updated
                        outcome = Outcome(effect: "confirmed", evidence: "sheet_opened")
                    } else {
                        let sheetID = current.panel.flatMap { panel in Self.onOwner(current.pid) { HandsAX.windowID(panel.sheet) } }
                        if let activeID = Self.onOwner(current.pid, {
                            guard let active = HandsAX.focusedWindow(pid: current.pid),
                                  HandsAX.string(active, kAXRoleAttribute) != "AXSheet" else { return nil as CGWindowID? }
                            return HandsAX.windowID(active)
                        }),
                           activeID != current.id, activeID != sheetID,
                           activeID != focusedWindowBeforeStep, activeID != attachedBeforeStep?.windowID,
                           let next = try? bind("window:\(activeID)", bringForward: false) {
                            rebound = .some(next)
                            outcome = Outcome(effect: "confirmed", evidence: "sheet_opened")
                        } else if current.panel == nil, let attached = Self.onOwner(current.pid, { AttachedSheet.read(current) }),
                                  attachedBeforeStep.map({
                                      !CFEqual($0.sheet, attached.sheet) && ($0.windowID == nil || $0.windowID != attached.windowID)
                                  }) ?? true {
                            var updated = current
                            updated.attachedSheet = attached
                            bound = updated
                            outcome = Outcome(effect: "confirmed", evidence: "sheet_opened")
                        }
                    }
                }
            }
            let chooserDidClose = chooserClosing && !explicitClose
                && (outcome.evidence == nil || outcome.evidence == "element_gone" || outcome.evidence == "window_closed")
                && bound.map { closed($0) || closes($0, within: 0.4) } == true
            if verb != "open", rebound == nil, outcome.stop == nil, gate.isRunning, let current = bound,
               panelDismissed || closed(current) || chooserDidClose
                || (!isEscapeClose && explicitClose && outcome.evidence != "tab_closed" && closes(current, within: 0.6))
                || (isEscapeClose && closes(current, within: 0.25)) {
                let replaceTimeout: TimeInterval = chooserClosing ? 2.5 : (explicitClose ? 0.3 : 1.0)
                if let next = replacement(for: current, before: windowsBefore, timeout: replaceTimeout) {
                    rebound = .some(next)
                    if chooserClosing { outcome = Outcome(effect: "confirmed", evidence: "window_opened") }
                } else if closing {
                    windowClosed = true
                    outcome = Outcome(effect: "confirmed", evidence: "window_closed")
                }
            }
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            if !gate.isRunning, verb != "wait", verb != "assert", outcome.status == "ok" || outcome.interrupted {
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
            // Track agent-mutated managed windows as dirty until a save is confirmed so `close_opened`
            // never closes an edited untitled document even if the app lags in updating `AXEdited`.
            // Pre-check step verb/key first so non-mutating steps (e.g. Meta+l, ArrowRight, press) make zero AX calls.
            if outcome.status == "ok", let current = bound,
               !HandsDesktop.nonDocumentBundles.contains(current.bundle),
               current.panel == nil, current.attachedSheet == nil,
               Self.isContentMutatingStep(step, inEditableText: true, inPanelOrSheet: false) {
                let focusNode: HandsNode? = {
                    guard let focus = outcome.focus ?? keyboard.destinations[n]?.target else { return nil }
                    return Self.onOwner(current.pid) { HandsAX.node(focus) }
                }()
                let isBrowserToolbar: Bool = {
                    guard Self.webBrowsers.contains(current.bundle) else { return false }
                    if let node, Self.browserToolbar(node, bundle: current.bundle) { return true }
                    if let focusNode, Self.browserToolbar(focusNode, bundle: current.bundle) { return true }
                    return false
                }()
                let isSearchField: Bool = {
                    let search: (HandsNode) -> Bool = { item in
                        item.role == "searchbox" || item.subrole == "AXSearchField"
                    }
                    if let node, search(node) { return true }
                    if let focusNode, search(focusNode) { return true }
                    return false
                }()
                let inEditableText: Bool = {
                    let editable: (HandsNode) -> Bool = { item in
                        guard item.role != "searchbox", item.subrole != "AXSearchField" else { return false }
                        return ["textbox", "combobox"].contains(item.role)
                            || ["AXTextArea", "AXTextField"].contains(item.axRole)
                    }
                    if let node, editable(node) { return true }
                    if let focusNode, editable(focusNode) { return true }
                    return false
                }()
                if Self.isContentMutatingStep(
                    step,
                    inEditableText: inEditableText,
                    inPanelOrSheet: false,
                    isNonDocumentField: isBrowserToolbar || isSearchField
                ) {
                    desktop.markDirtyByAgent(current.id)
                }
            }
            // Where the plan's keys go next, and whether a selection there is the plan's own.
            if outcome.status == "ok", let current = bound {
                recordKeyboard(step, index: n, node: node, in: current, outcome: outcome, keyboard: &keyboard)
            }
            // After an open the plan acts in the window it brought forward (or in none, if none came).
            var newTarget: String?
            if windowClosed, let old = bound {
                if let settle { Self.onOwner(old.pid) { settle.end() } }
                desktop.tombstone(old.id)
                bound = nil
                settle = nil
                closedWindow = true
                keyboard.focusIntent = nil
                keyboard.planSelection = nil
            }
            if let rebound {
                if let old = bound, let settle { Self.onOwner(old.pid) { settle.end() } }
                bound = rebound
                settle = rebound.map { HandsSettle(pid: $0.pid) }
                newTarget = rebound.map { "window:\($0.id)" }
                if let next = rebound {
                    boundApp = nil
                    menuWatch.watch(next.pid)
                    registerOpened(next, step: step, before: windowlessBefore ?? windowsBefore, opening: opening)
                    desktop.used(next.id, app: next.app, title: next.title)
                    recordWork(next)
                    approvedSize = nil
                    layout = observed[next.id]?.matching(next)?.size ?? windowFrame(next)?.size
                    planImage = nil // A replacement window cannot inherit the original picture.
                    if !strict, gate.isRunning { tidyDesktop(keep: next) }
                }
                keyboard.focusIntent = nil
                keyboard.planSelection = nil
            }
            var entry: JSONObject = ["i": n, "status": outcome.status, "ms": ms]
            if approvedReceivers != nil { entry["route"] = method.route }
            if let refNow { entry["ref_now"] = refNow }
            if let effect = outcome.effect { entry["effect"] = effect }
            if outcome.effect == "confirmed", let evidence = outcome.evidence { entry["evidence"] = evidence }
            if let verification = outcome.verification { entry["verification"] = verification }
            if windowClosed { entry["closed"] = true }
            if let hit = outcome.hit ?? (pointer && outcome.stop != "system_security" ? pointerAt?.hits.first?.json : nil) { entry["hit"] = hit }
            if outcome.status == "failed", let reason = outcome.stop { entry["reason"] = String(reason.prefix(64)) }
            if let newTarget { entry["target"] = newTarget }
            results[index] = entry
            if HandsRules.unconfirmed(step, result: entry, mac: true) {
                unverified.append(n)
                unverifiedMeta[n] = (input: dispatchInput, pauses: dispatchPauses,
                                     windowID: bound?.id ?? windowBeforeStep, hadPanel: bound?.panel != nil || hadPanelBeforeStep,
                                     unsatisfiedChecks: unsatisfiedChecksBefore)
            }
            // Emit exactly once, after any inline expectation and its pause
            // handling have settled the receipt. Never redispatch the action.
            defer {
                emitStepFinished(planId: planId, step: n, verb: verb, entry: results[index])
            }
            if outcome.status == "ok", outcome.effect == "confirmed", let frame {
                acting(intent, description, n, of: steps.count, target: frame, ripple: verb == "press",
                       change: change ? description : nil)
            }
            report(.stepLog(HandsStepLogItem(index: n, description: description, status: outcome.status == "ok" ? .ok : .failed, durationMs: ms)))
            if outcome.status == "unknown" {
                cursor += 1
                continue
            }
            if let reason = outcome.stop {
                blockedByMenu = outcome.blockedByMenu
                var detail = outcome.detail
                if reason == "secure_input" {
                    handback = true
                    if secureInputHandbackInfo == nil {
                        let owner = currentSecureInputOwner()
                        let inferred = owner?.inferredFromFrontmost ?? true
                        let holderApp = owner?.app ?? bound?.app ?? boundApp?.app ?? "another app"
                        let holderBundle = owner?.bundle ?? bound?.bundle ?? boundApp?.bundle ?? ""
                        let holderPid = owner?.pid ?? bound?.pid ?? boundApp?.pid
                        secureInputHandbackInfo = (holderPid, holderApp, holderBundle, inferred)
                        if detail == nil { detail = HandsGuard.secureInputDetail(owner: owner, fallbackApp: holderApp) }
                    }
                } else if reason == "secure_field" {
                    handback = true
                }
                stop = ("stopped", reason, detail, [])
                stopNode = node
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
                var checked = bound.map { checking(expect, node: checkNode, bound: $0, expires: expires) } ?? ("There is no window to check.", false)
                // A pause while the check was still false is not its answer: wait for Resume and check again (the
                // step is not repeated). A Stop ends the plan as stopped, never as a failed check.
                while checked.failed != nil, checked.interrupted, let current = bound {
                    // Paused as the run loop is: Resume offered, the same nine-minute limit.
                    guard holdWhilePaused() else { break }
                    // Only a running plan reads again: stopped (or anything else) ends here.
                    guard gate.isRunning else { break }
                    checked = checking(expect, node: checkNode, bound: current, expires: expires)
                }
                if gate.isStopped || stop != nil { break }
                let failed = checked.failed
                if let failed {
                    let timedOut = ProcessInfo.processInfo.systemUptime >= expires
                    results[index]["status"] = "failed"
                    results[index]["reason"] = timedOut ? "timeout" : "expect_failed"
                    stop = ("stopped", timedOut ? "timeout" : "expect_failed", timedOut ? nil : failed, [])
                    stopNode = node
                    break
                }
                let stillUnverified = unverified.contains(n)
                let pausesUnchanged = gate.observe().pauses == dispatchPauses
                let inputUnchanged = gate.inputStamp == dispatchInput
                let cleanDispatch = outcome.status == "ok"
                    && (outcome.verification == nil || outcome.verification == "dispatch_only")
                    && ["unverified", "sent"].contains(results[index].string("effect"))
                    && gate.isRunning && pausesUnchanged && inputUnchanged
                if let field = expectedChange, let bound, rebound == nil, cleanDispatch,
                   let target = expect["target"] as? JSONObject, let wanted = expect["value"] as? String,
                   case .node(let fresh, _) = resolve(target, in: bound),
                   CFEqual(field.element, fresh.element), field.fingerprint == fresh.fingerprint,
                   HandsText.exact(fresh.valueText, wanted) {
                    outcome.effect = "confirmed"
                    outcome.evidence = "value_changed"
                    if outcome.verification == "dispatch_only" { outcome.verification = nil }
                    results[index]["effect"] = "confirmed"
                    results[index]["evidence"] = "value_changed"
                    if results[index].string("verification") == "dispatch_only" { results[index].removeValue(forKey: "verification") }
                    unverified.removeAll { $0 == n }
                    unverifiedMeta.removeValue(forKey: n)
                } else if Self.shouldUpgradeEffectFromExpect(
                    stepStatus: outcome.status,
                    effect: results[index].string("effect"),
                    verification: outcome.verification,
                    stillUnverified: stillUnverified,
                    expectPreSatisfied: expectPreSatisfied,
                    isRunning: gate.isRunning,
                    pausesUnchanged: pausesUnchanged,
                    inputUnchanged: inputUnchanged
                ) {
                    outcome.effect = "confirmed"
                    outcome.evidence = "expect_matched"
                    if outcome.verification == "dispatch_only" { outcome.verification = nil }
                    results[index]["effect"] = "confirmed"
                    results[index]["evidence"] = "expect_matched"
                    if results[index].string("verification") == "dispatch_only" { results[index].removeValue(forKey: "verification") }
                    unverified.removeAll { $0 == n }
                    unverifiedMeta.removeValue(forKey: n)
                }
            }
            // Plan-level confirmation: clear an earlier sent/dispatch_only step only when this later step
            // proves an actual state transition (an assert/wait that was FALSE before the earlier step and
            // now holds, or a confirmed action in a newly opened/rebound window or Save panel).
            if !unverified.isEmpty, outcome.status == "ok", gate.isRunning {
                let currentPauses = gate.observe().pauses
                let currentInput = gate.inputStamp
                let isVerifiedCheck = verb == "assert" || (verb == "wait" && (step["until"] != nil || step["gone"] != nil))
                let isVerifiedAction: Bool = {
                    guard !isVerifiedCheck, !unverified.contains(n) else { return false }
                    let verification = results[index]["verification"] as? String
                    let safeVerification = verification == nil || verification == "editor_only"
                    return results[index].string("effect") == "confirmed" && safeVerification
                        && (results[index]["evidence"] != nil || rebound != nil)
                }()
                let confirmedEarlier = unverified.filter { k in
                    guard k < n, let meta = unverifiedMeta[k],
                          meta.pauses == currentPauses, meta.input == currentInput else { return false }
                    let prevVerb = steps[k - 1].string("do")
                    let prev = results[k - 1]
                    let prevVerification = prev["verification"] as? String
                    guard ["sent", "unverified"].contains(prev.string("effect")),
                          prevVerification == nil || prevVerification == "dispatch_only" else { return false }
                    if isVerifiedCheck {
                        return Self.followUpCheckConfirmableVerbs.contains(prevVerb) && meta.unsatisfiedChecks.contains(n)
                    }
                    if isVerifiedAction {
                        guard Self.followUpActionConfirmableVerbs.contains(prevVerb) else { return false }
                        return rebound != nil || bound?.id != meta.windowID || (bound?.panel != nil && !meta.hadPanel)
                    }
                    return false
                }
                for k in confirmedEarlier {
                    results[k - 1]["effect"] = "confirmed"
                    results[k - 1]["evidence"] = "expect_matched"
                    if results[k - 1].string("verification") == "dispatch_only" {
                        results[k - 1].removeValue(forKey: "verification")
                    }
                    unverified.removeAll { $0 == k }
                    unverifiedMeta.removeValue(forKey: k)
                    emitStepFinished(planId: planId, step: k, verb: steps[k - 1].string("do"), entry: results[k - 1])
                }
            }
            // Mid-plan sheet/panel unwind: when a step dismisses Go to Folder (`panel.location`)
            // or an attached sheet, unwind immediately so the next step targets the parent cleanly.
            if var current = bound {
                var updated = false
                if let panel = current.panel {
                    let unwound = Self.onOwner(current.pid) { panel.unwound(in: current) }
                    if unwound.location == nil, panel.location != nil {
                        current.panel = unwound
                        updated = true
                    } else if Self.onOwner(current.pid, { unwound.dismissed(current) }) {
                        current.panel = nil
                        updated = true
                    }
                }
                if let attached = current.attachedSheet {
                    let unwound = Self.onOwner(current.pid) { attached.unwound(in: current) }
                    let changed: Bool = {
                        guard let unwound else { return true }
                        return unwound.windowID != attached.windowID || !CFEqual(unwound.sheet, attached.sheet)
                    }()
                    if changed {
                        current.attachedSheet = unwound
                        updated = true
                    }
                }
                if updated { bound = current }
            }
            if strict && unverified.contains(n) {
                stop = ("unconfirmed", "effect_unconfirmed", nil, [])
                break
            }
            let openedSheetOnPurpose = outcome.evidence == "sheet_opened" && n == steps.count
            if step["expect"] == nil, rebound == nil, !openedSheetOnPurpose, let bound, modalCount(bound) > sheetsBefore {
                let unexpectedModal: Bool = Self.onOwner(bound.pid) {
                    // Genuine attached sheets or modal/system dialogs always trigger `dialog`;
                    // inline non-modal popovers or owned formula editors (e.g. Numbers `=`) do not.
                    if !HandsWindows.sheetElements(of: bound.window).isEmpty { return true }
                    let app = AXUIElementCreateApplication(bound.pid)
                    HandsAX.setTimeout(app)
                    let windows = HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
                    let hasTrueModal = windows.contains { win in
                        guard !CFEqual(win, bound.window) else { return false }
                        let subrole = HandsAX.string(win, kAXSubroleAttribute) ?? ""
                        let isModal = HandsAX.attribute(win, kAXModalAttribute) as? Bool == true
                        return isModal || subrole == "AXSystemDialog"
                    }
                    if hasTrueModal { return true }
                    if let childFocus = outcome.focus,
                       HandsWindows.isInsideOwnedChild(childFocus, of: bound, allowUnobservedSheets: false) {
                        return false
                    }
                    return !HandsWindows.ownedChildren(of: bound).contains {
                        $0.kind == .popover || $0.kind == .floatingPanel
                    }
                }
                if unexpectedModal {
                    stop = ("stopped", "dialog", nil, [])
                    cursor += 1
                    break
                }
            }
            cursor += 1
        }

        // No more input will be dispatched. Finish a pending takeover before the passive readback.
        if gate.isPaused { _ = holdWhilePaused() }
        // Finish: the honest result, with fresh refs where the agent needs them.
        let final: (status: String, reason: String)
        if gate.current == .taken {
            // Before any other reason: nothing is read back from a Mac that is theirs.
            final = ("stopped_by_user", "taken_over")
        } else if gate.isStopped, stop == nil || stop?.reason == "stopped_by_user" {
            let byYou = gate.stoppedByPerson
            let why = gate.lastReason
            final = byYou ? ("stopped_by_user", why == .accessibilityRevoked ? "accessibility_revoked" : "stopped_by_user") : ("stopped", "stopped")
        } else if let stop {
            final = (stop.status, stop.reason)
        } else if !unverified.isEmpty {
            final = ("unconfirmed", "effect_unconfirmed")
        } else if ProcessInfo.processInfo.systemUptime >= expires {
            final = ("stopped", "timeout")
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
            let sensitiveStop = valueCheck || changedAfterApproval
                || ["secure_input", "secure_field", "system_security", "password_manager", "foveo_ui", "browser_window", "app_declined", "denied_app"].contains(stop.reason)
            let explicitFull = plan.string("failure_context") == "full" && !sensitiveStop
            if !stop.candidates.isEmpty { parts.append(stop.candidates.joined(separator: "\n")) }
            else if intro.hasSuffix("Fresh refs:") || intro.hasSuffix("these refs:") || (explicitFull && stop.reason == "would_replace_selection") {
                if let live {
                    if explicitFull {
                        parts.append(outline(live, maxChars: 4800).text)
                    } else {
                        let node = stopNode, ref = stopRef, near = stopNear, stopReason = stop.reason
                        parts.append(Self.onOwner(live.pid) { compactContextNow(live, node: node, ref: ref, near: near, reason: stopReason) })
                    }
                }
            }
            context = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        } else if final.status == "stopped_by_user" {
            context = ["accessibility_revoked", "taken_over"].contains(final.reason) ? Self.reasonText[final.reason]! : "The person stopped the plan. Nothing after that step ran."
        } else if final.status == "stopped" {
            context = "Stopped. Nothing after that step ran."
        } else {
            context = finalContext(plan, live: live, moved: moved, unbound: bound == nil,
                                   closedWindow: closedWindow, before: before)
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
        if gate.handsOver {
            // A password is theirs to type: the same takeover, with nothing that clears it but their Resume.
            if handback || secureInputHandbackInfo != nil || (escapingSecureInput != nil && isSecureInputActive),
               stateLock.withLock({ ends == planEnds }) { gate.take(.password) }
            report(.planEnded(status: final.status, text: text, handback: false))
        } else if let info = secureInputHandbackInfo {
            stateLock.withLock {
                if ends == planEnds {
                    handbackState = .secureInput(pid: info.pid, app: info.app, bundle: info.bundle)
                }
            }
            let cleanApp = info.inferred ? "" : HandsAX.clean(info.app, 60)
            let hudDetail = cleanApp.isEmpty
                ? "Click out of the password field, or Resume once done."
                : "Click out of the password field in \(cleanApp), or Resume once done."
            report(.secureInputHandback(app: cleanApp, text: hudDetail))
        } else if let remaining = escapingSecureInput, isSecureInputActive {
            // Escape open failed while Secure Event Input remained active: keep the HUD in secure-input handback.
            let owner = currentSecureInputOwner()
            let cleanApp = (owner?.inferredFromFrontmost == false) ? HandsAX.clean(owner?.app ?? remaining.app, 60) : ""
            let hudDetail = cleanApp.isEmpty
                ? "Click out of the password field, or Resume once done."
                : "Click out of the password field in \(cleanApp), or Resume once done."
            report(.secureInputHandback(app: cleanApp, text: hudDetail))
        } else {
            if handback {
                stateLock.withLock {
                    if ends == planEnds {
                        handbackState = .secureField(windowID: bound?.id ?? 0, app: bound?.app ?? "")
                    }
                }
            }
            report(.planEnded(status: final.status, text: text, handback: handback))
        }
        var reply = finish(final.status, final.reason, context: context)
        appendProof(to: &reply, plan: plan, status: final.status, live: live, bound: bound,
                    handback: handback, observed: observed)
        return withoutTheirs(complete(reply))
    }
}
