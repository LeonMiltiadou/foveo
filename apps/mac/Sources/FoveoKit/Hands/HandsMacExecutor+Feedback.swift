import AppKit
import ApplicationServices

extension HandsMacExecutor {
    // MARK: Run

    struct Outcome {
        var status = "ok"
        var effect: String?
        var stop: String?
        var detail: String?
        var interrupted = false
        var blockedByMenu = false
        var updatingAddress: AXUIElement?
        /// What Foveo read that confirms the step (with effect confirmed).
        var evidence: String?
        /// What the observation can prove, independently of successful dispatch.
        var verification: String?
        /// What a pointer step landed on: role, name and ref.
        var hit: JSONObject?
        /// The element the step left keyboard focus in (fill, type, focus), for the next untargeted key.
        var focus: AXUIElement?

        /// Confirmed with what proves it, or the fallback effect when nothing readable changed.
        static func read(_ evidence: String?, otherwise: String = "sent", interrupted: Bool = false) -> Outcome {
            Outcome(effect: evidence == nil ? otherwise : "confirmed", interrupted: interrupted, evidence: evidence)
        }
    }

    static let reasonText: [String: String] = [
        "ambiguous_target": "Two or more controls match that target. Use one of these refs:",
        "stale_ref": "That ref is gone or changed since the look. Fresh refs:",
        "unknown_ref": "No look gave that ref. Use a ref from the latest look. Fresh refs:",
        "not_found": "Nothing in the window matches that target. Fresh refs:",
        "window_closed": "The window closed.",
        "app_not_responding": "The app did not answer. Wait for it to respond, then look at the same window and check for any changes before continuing.",
        "not_visible": "The item is still outside the visible area or its position cannot be verified. Scroll the containing list and look again.",
        "dialog": "A dialog or sheet opened. The person can answer it; look again afterwards.",
        "secure_field": "This field may hold a password, payment detail or verification code. Foveo leaves it to the person.",
        "secure_input": "Secure typing is on (a password prompt is open). Foveo hands it to the person and never types there.",
        "system_security": "Hands never acts on the login window, security prompts or privacy settings.",
        "foveo_ui": "That target is part of Foveo itself.",
        "browser_window": "Chrome windows are driven by Foveo for Chrome. Use a tab: target.",
        "browser_unavailable": HandsGuard.browserUnavailableText,
        "needs_accessibility": "That control ignores Accessibility and Foveo cannot use the pointer here. Ask the person to click it.",
        "expect_failed": "A check after the step failed. Fresh refs:",
        "assert_failed": "The check did not hold. Fresh refs:",
        "wait_timeout": "The wait ran out. Fresh refs:",
        "noop": "Nothing changed after that step. Fresh refs:",
        "disabled": "The control is disabled. Fresh refs:",
        "not_editable": "That target does not take text. Fresh refs:",
        "not_toggle": "That target is not a checkbox or switch. Fresh refs:",
        "not_supported": "Foveo cannot do that here. Fresh refs:",
        "off_display": "That point is off every display (the window runs off the screen there), so Foveo did not use the pointer. Choose a point that shows, or ask the person to move the window.",
        "step_failed": "The step did not work. Fresh refs:",
        "denied": "The step was not allowed.",
        "window_resized": "The window changed size. Look again and plan new coordinates before continuing.",
        "timeout": "Approval expired. The requested action did not run.",
        "pause_timeout": "The plan stayed paused too long and was stopped.",
        "accessibility_revoked": "Accessibility permission was turned off, so Hands stopped.",
        "taken_over": "The person has the Mac. Nothing runs until they press Resume. Then look again before you continue.",
        "screen_locked": "The Mac is locked. Nothing ran.",
        "takeover_unavailable": "Foveo cannot see the person take over, so nothing ran. Check its Accessibility permission.",
        "input_during_approval": "There was other input before the approved action could run. The action was not sent.",
        "approval_focus_changed": "The foreground window changed while the question was open. Hands left it alone. The approved action was not sent.",
        "approval_resume_failed": "Hands could not get back to the exact work window after Allow. The approved action was not sent.",
        "app_declined": "The person did not allow Foveo to use this app.",
        "no_window": "That step needs a window. Open an app first, or pass a window: target from hands_status.",
        "window_parked": "The window is still tucked away. Check the desktop limit and open dialogs, or ask the person to use Show.",
        "app_hidden": "The app is hidden. Show the app before looking at this window.",
        "window_not_visible": "The window is not visible. It may be minimized, on another Space or still switching. Check hands_status before continuing.",
        "password_manager": "Hands never drives a password manager or Keychain Access. The person uses it.",
        "app_not_found": "Check the name in hands_status, or use the app's bundle id.",
        "denied_app": "This app is on the Hands deny list.",
        "blocked_url": "Hands opens http and https addresses only, and never a browser's own pages.",
        "live_input_off": "This copy of Foveo never opens apps or uses the pointer (tests and Foveo Dev).",
        "out_of_bounds": "That point is outside the window. Use 0 to 1 with space normalized, or points inside the window with space window.",
        "occluded": "Something else covers that point (another window, or Foveo's pill). Move it, or choose a point that shows.",
        "window_hidden": "The window did not come to the front, so Foveo did not use the pointer.",
        "fill_unverified": "Foveo could not verify the complete value. Check it before continuing. Fresh refs:",
        "target_changed": "The target moved, changed or disappeared before the action. Look again and check its current position. Fresh refs:",
        "focus_elsewhere": "Check the intended window and field before continuing. Do not retry an edit until you have checked its result. Fresh refs:",
        "would_replace_selection": "Text the plan did not select is selected there, and that key would replace it, so Foveo did not press it.",
        "removed_text": "That key took text away it was not meant to, so Foveo stopped. Undo may bring it back. Fresh refs:",
    ]

    /// A step under way, for the bar: "Filling "Name" · 3/7", with brackets on the control.
    func acting(_ intent: String, _ step: String, _ n: Int?, of count: Int, target: CGRect? = nil, ripple: Bool = false,
                        note: String? = nil, change: String? = nil) {
        report(.acting(HandsActing(intent: intent, step: step, progress: n.map { "\($0)/\(count)" }, target: target, ripple: ripple, note: note, change: change),
                       agent: nil))
    }

    func label(_ step: JSONObject, _ name: String?) -> String {
        let quoted = (name ?? HandsRules.targetLabel(step)).isEmpty ? "" : " \"\(HandsAX.clean(name ?? HandsRules.targetLabel(step), 40))\""
        switch step.string("do") {
        case "press": return "Clicking\(quoted)"
        case "fill": return "Filling\(quoted)"
        case "type": return "Typing\(quoted.isEmpty ? "" : " in\(quoted)")"
        case "key": return "Pressing \(HandsRules.chord(step.string("key")))"
        case "select": return "Choosing \"\(HandsAX.clean(step.string("option"), 40))\""
        case "toggle": return "Turning\(quoted) \((step["on"] as? Bool ?? true) ? "on" : "off")"
        case "menu": return "Choosing \(HandsApplicationMenu.title(step))"
        case "scroll": return "Scrolling"
        case "hover": return "Pointing at\(quoted)"
        case "focus": return "Focusing\(quoted)"
        case "wait": return "Waiting"
        case "assert": return "Checking"
        case "open": return step["app"] != nil ? "Opening \(HandsAX.clean(name ?? step.string("app"), 40))" : "Opening \(URL(string: step.string("url"))?.host ?? "a page")"
        case "click_at": return step["button"] as? String == "right" ? "Right-clicking a point" : (step["clicks"] as? Int == 2 ? "Double-clicking a point" : "Clicking a point")
        case "drag": return "Dragging"
        case "stroke": return "Drawing a stroke"
        default: return step.string("do").capitalized
        }
    }

    static let quitReason = "Quitting closes all windows in this app. Check for unsaved work in other windows first."

    private static func quitsApp(_ step: JSONObject) -> Bool {
        if step.string("do") == "key" { return HandsRules.chord(step.string("key")) == "Meta+q" }
        guard step.string("do") == "menu", let path = step["path"] as? [String], path.count == 2 else { return false }
        return path[1] == "Quit " + path[0]
    }

    /// What a question in the pill is about, as a short phrase: "press Enter in Notes".
    func askWhat(_ step: JSONObject, _ name: String?, app: String) -> String {
        if Self.pointerVerbs.contains(step.string("do")) {
            let what = (name ?? "").isEmpty ? "a control" : "\"\(HandsAX.clean(name ?? "", 40))\""
            if step.string("do") == "drag" {
                func endpoint(_ key: String) -> String {
                    if let (x, y) = HandsPointer.coordinates(step[key]) {
                        return String(format: "(%.2f, %.2f)", x, y)
                    }
                    guard let target = step[key] as? JSONObject else { return "unknown" }
                    return HandsAX.clean((target["name"] ?? target["text"] ?? target["ref"]) as? String ?? "control", 35)
                }
                let space = step["space"] as? String ?? "normalized"
                return "drag from \(endpoint("from")) to \(endpoint("to")) in \(HandsAX.clean(app, 40)) (\(space))"
            }
            if step.string("do") == "stroke" { return "draw a stroke in \(app)" }
            return "press \(what) in \(app)"
        }
        if Self.quitsApp(step) { return "quit \(HandsAX.clean(app, 60))" }
        if step.string("do") == "menu" { return "choose \(HandsApplicationMenu.title(step)) in \(HandsAX.clean(app, 60))" }
        let what = label(step, name).replacingOccurrences(of: "Clicking", with: "press").replacingOccurrences(of: "Pressing", with: "press")
        return "\(what.prefix(1).lowercased() + what.dropFirst()) in \(app)"
    }

    /// Why a step asks first, in one sentence. `returnWhy`: what a Return key would do here, if it sends.
    func askWhy(_ step: JSONObject, _ node: HandsNode?, pointerSubmit: String?, returnWhy: String?, hubAsked: Bool) -> String {
        if Self.quitsApp(step) { return Self.quitReason }
        if step.string("do") == "menu" { return "Menu commands can change this document or the whole app. Check the command before allowing it." }
        if let returnWhy { return returnWhy }
        if step.string("do") == "key" {
            let chord = HandsRules.chord(step.string("key"))
            if chord == HandsRules.chord("Meta+Shift+q") { return "This shortcut can log you out and close all your apps." }
            if chord.hasSuffix("+Delete") || chord.hasSuffix("+Backspace") { return "This shortcut can delete selected items. Check the selection first." }
            if chord.hasSuffix("+Enter") && HandsRules.isSubmitChord(chord) { return "This shortcut can send or submit work. Check the destination first." }
        }
        if pointerSubmit == "" { return "Foveo could not verify what is at this point. Check it before allowing." }
        if pointerSubmit != nil { return "This point may send, pay or delete. Check the target before allowing it." }
        if tier(step, node) == "submit" {
            if step.string("do") == "select" {
                return "This choice may send, pay or delete. Check the option before allowing it."
            }
            let name = node?.name ?? HandsRules.targetLabel(step)
            return "It would press \(name.isEmpty ? "a control" : "\"\(HandsAX.clean(name, 40))\""), and sending, paying or deleting asks first."
        }
        return hubAsked ? "This step needs approval under the current Hands rules." : "Sending, paying or deleting asks first."
    }

    /// Sleeps in short slices; false the moment the gate leaves running.
    func dwell(_ seconds: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            guard gate.isRunning else { return false }
            Thread.sleep(forTimeInterval: min(0.015, end.timeIntervalSinceNow))
        }
        return gate.isRunning
    }
}
