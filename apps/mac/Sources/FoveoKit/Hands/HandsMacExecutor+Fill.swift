import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// A day/month spin field can read back the requested number without changing the
    /// page's date. Do not type into individual parts as if they were whole text fields.
    static func componentGuard(_ node: HandsNode, web: Bool? = nil) -> Outcome? {
        guard web ?? inWebArea(node.element) else { return nil }
        var current: AXUIElement? = node.element
        for _ in 0..<8 {
            guard let here = current else { break }
            let role = HandsAX.string(here, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" || role == "AXWindow" { break }
            if ["AXDateField", "AXTimeField", "AXDateTimeArea", "AXIncrementor"].contains(role)
                || HandsAX.string(here, "AXARIARole") == "spinbutton"
                || ((HandsAX.attribute(here, "AXDateTimeComponents") as? NSNumber)?.intValue ?? 0) > 0 {
                return Outcome(status: "failed", stop: "fill_unverified",
                               detail: "Nothing was typed. This control exposes a date/time component or stepper. Pass YYYY-MM-DD to fill on the whole date control (role \"date\") instead, or use the picker and verify the whole value before submitting.",
                               verification: "component_only")
            }
            current = HandsAX.parent(here)
        }
        return nil
    }

    /// Only a whole, named date control can authorize a composite edit. Each
    /// part must remain inside that same control through the final readback.
    private func fillDate(_ text: String, node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        let refused = Outcome(status: "failed", stop: "fill_unverified",
                              detail: "Check the complete date before continuing. No part will be retried.", verification: "component_only")
        guard text.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}/#) != nil else { return refused }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd"
        guard let date = format.date(from: text), format.string(from: date) == text else { return refused }
        let parts = text.split(separator: "-").map(String.init)
        let values = ["year": parts[0], "month": parts[1], "day": parts[2]]
        var fields = [String: AXUIElement]()
        var ambiguous = false
        let partial = HandsAX.walk(node.element, budget: 0.15, maxNodes: 48) { child, depth, _ in
            guard depth > 0 else { return true }
            guard !child.secure, !child.refuses else { return false }
            if child.axRole == "AXIncrementor" || HandsAX.string(child.element, "AXARIARole") == "spinbutton" {
                let names = values.keys.filter { HandsRules.words(child.name).contains($0) }
                if names.count != 1 || fields[names[0]] != nil { ambiguous = true }
                else { fields[names[0]] = child.element }
            }
            return true
        }
        guard !partial, !ambiguous, fields.count == 3, canPost else { return refused }
        let stamp = gate.inputStamp
        let pauses = gate.observe().pauses
        func valid(_ field: AXUIElement) -> Bool {
            gate.isRunning && !gate.recentInput && gate.observe().pauses == pauses && gate.inputStamp == stamp &&
                !HandsGuard.secureInputOn && keyboardWindow(bound) && owns(field, in: bound) &&
                HandsAX.isInside(field, node.element) && HandsAX.node(node.element)?.fingerprint == node.fingerprint
        }
        for name in ["year", "month", "day"] {
            guard let field = fields[name], let digits = values[name], valid(field) else { return refused }
            _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            settle.wait(quiet: quiet)
            for digit in digits {
                guard let (code, flags) = HandsSynthetic.parse(String(digit)),
                      let down = synthetic.key(code, down: true, flags: flags), let up = synthetic.key(code, down: false, flags: flags),
                      valid(field), readyForInput(field, bound) else { return refused }
                post(down, pid: bound.pid)
                post(up, pid: bound.pid)
            }
            settle.wait(quiet: quiet)
        }
        for (name, field) in fields {
            guard valid(field), let value = HandsAX.node(field)?.valueText, let actual = Int(value),
                  let wanted = values[name], actual == Int(wanted) else { return refused }
        }
        // The last digit can advance focus to another component of this date.
        // Pin only a field we just verified, never an arbitrary new responder.
        guard let focus = keyboardFocus(bound), fields.values.contains(where: { CFEqual($0, focus) }),
              valid(focus), readyForInput(focus, bound) else { return refused }
        return Outcome(effect: "confirmed", evidence: "value_changed", verification: "editor_only", focus: focus)
    }

    /// Chromium can advertise a writable slider with zero for both limits and
    /// ignore direct AX writes. Advance only after observing each previous change.
    private func adjustSlider(_ node: HandsNode, from start: Double, to target: Double,
                              bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        let field = node.element
        let stamp = gate.inputStamp
        let pauses = gate.observe().pauses
        let uncertain = Outcome(status: "failed", stop: "fill_unverified",
                                detail: "Check the slider. It may have moved only part of the way.")
        let increasing = target > start
        let keyOptions = increasing ? ["ArrowUp", "ArrowRight"] : ["ArrowDown", "ArrowLeft"]
        guard canPost,
              let primary = HandsSynthetic.parse(keyOptions[0]),
              keyboardWindow(bound), !HandsGuard.secureInputOn, gate.isRunning, !gate.recentInput,
              gate.inputStamp == stamp, gate.observe().pauses == pauses else {
            return focusFailure(bound)
        }
        var activeKey = primary
        _ = AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard awaitFocus(field, bound: bound, settle: settle) != nil else { return focusFailure(bound) }
        func value() -> Double? {
            guard let observed = currentChoice(node, in: bound)?.valueText.flatMap(Double.init), observed.isFinite,
                  readyForInput(field, bound), !gate.recentInput, gate.inputStamp == stamp,
                  gate.observe().pauses == pauses else { return nil }
            return observed
        }
        var previous = start
        let deadline = min(ProcessInfo.processInfo.systemUptime + 4, settle.planEnd)
        var triedAlternateKey = false
        for stepIndex in 0..<128 {
            if settle.expired || ProcessInfo.processInfo.systemUptime >= deadline {
                return stepIndex == 0 ? Outcome(status: "not_run", stop: "timeout") : uncertain
            }
            guard let down = synthetic.key(activeKey.0, down: true, flags: activeKey.1),
                  let up = synthetic.key(activeKey.0, down: false, flags: activeKey.1),
                  value() == previous else { return uncertain }
            post(down, pid: bound.pid)
            post(up, pid: bound.pid)
            let until = min(deadline, ProcessInfo.processInfo.systemUptime + 0.3)
            var next: Double
            repeat {
                settle.wait(quiet: 0.01, cap: 0.02)
                guard let observed = value() else { return uncertain }
                next = observed
            } while next == previous && ProcessInfo.processInfo.systemUptime < until
            if next == previous, !triedAlternateKey, let alternate = HandsSynthetic.parse(keyOptions[1]) {
                triedAlternateKey = true
                activeKey = alternate
                continue
            }
            if abs(next - target) <= 0.0001 {
                settle.wait(quiet: quiet)
                guard let settled = value(), abs(settled - target) <= 0.0001 else { return uncertain }
                return Outcome(effect: "confirmed", evidence: "value_changed", focus: field)
            }
            guard (increasing ? next > previous && next < target : next < previous && next > target),
                  abs(target - next) >= abs(next - previous) else { return uncertain }
            previous = next
        }
        return uncertain
    }

    private func editableWindow(_ bound: Bound) -> Bool {
        (bound.panel == nil && bound.attachedSheet == nil) ? HandsWindows.sheetElements(of: bound.window).isEmpty : keyboardWindow(bound)
    }

    /// Choose a single write path and read it back without replaying uncertain
    /// input. This verifies the editor, never a committed file.
    func fill(_ text: String, into node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval,
                      formatted: String?, backgroundOnly: Bool = false, checkApproval: () -> Outcome?) -> Outcome {
        let element = node.element
        let web = Self.inWebArea(element)
        if node.role == "date", web { return fillDate(text, node: node, bound: bound, settle: settle, quiet: quiet) }
        if node.role == "slider" {
            func limit(_ attribute: String) -> Double? {
                let raw = HandsAX.attribute(element, attribute)
                if let string = raw as? String { return Double(string) }
                return HandsValidator.number(raw)
            }
            let valueWritable = settable(element, kAXValueAttribute)
            guard let value = Double(text), value.isFinite,
                  let low = limit(kAXMinValueAttribute), let high = limit(kAXMaxValueAttribute),
                  valueWritable || (low < high && canPost),
                  let current = currentChoice(node, in: bound), let before = current.valueText.flatMap(Double.init),
                  before.isFinite, low.isFinite, high.isFinite else {
                return Outcome(status: "failed", stop: "not_supported", detail: "Check the slider's range and current value.")
            }
            if before == value { return Outcome(effect: "confirmed") }
            if web, low == 0, high == 0 {
                // With no usable bounds, restrict key-based edits to whole
                // percentages. Never probe arbitrary distances or fractions.
                guard (0...100).contains(before), (0...100).contains(value),
                      before.rounded() == before, value.rounded() == value else {
                    return Outcome(status: "failed", stop: "not_supported",
                                   detail: "The slider did not expose a range. Check its limits and step before editing.")
                }
                return adjustSlider(current, from: before, to: value, bound: bound, settle: settle, quiet: quiet)
            }
            guard low < high, low <= value, value <= high else {
                return Outcome(status: "failed", stop: "not_supported", detail: "Check the slider's range and current value.")
            }
            guard gate.isRunning, !gate.recentInput, editableWindow(bound), owns(element, in: bound) else { return focusFailure(bound) }
            if let failure = checkApproval() { return failure }
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            if valueWritable {
                let requested: CFTypeRef
                if current.value is String { requested = text as CFString }
                else { requested = NSNumber(value: value) }
                _ = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, requested)
                settle.wait(quiet: quiet)
                if let settled = currentChoice(node, in: bound)?.valueText.flatMap(Double.init), abs(settled - value) <= 0.0001 {
                    return Outcome(effect: "confirmed", evidence: "value_changed")
                }
                if let unchanged = currentChoice(node, in: bound)?.valueText.flatMap(Double.init),
                   unchanged == before, canPost, value.rounded() == value, before.rounded() == before {
                    return adjustSlider(current, from: before, to: value, bound: bound, settle: settle, quiet: quiet)
                }
                return Outcome(status: "failed", stop: "fill_unverified", detail: "The slider did not confirm the requested value.")
            }
            return adjustSlider(current, from: before, to: value, bound: bound, settle: settle, quiet: quiet)
        }
        if let blocked = Self.componentGuard(node, web: web) { return blocked }
        let chrome = !web && Self.browserChrome(node, bundle: bound.bundle)
        let richTextArea = !web && !chrome && node.axRole == "AXTextArea"
        let valueSettable = settable(element, kAXValueAttribute)
        func matchesFill(_ value: String?, before: String?) -> Bool {
            verifiedEdit(value, expected: text, before: before, formatted: formatted)
                || (richTextArea && Self.verifiedRichTextInsert(before: before, after: value, expected: text, text: text))
        }
        guard ["textbox", "searchbox", "combobox"].contains(node.role) || valueSettable else {
            return Outcome(status: "failed", stop: "not_editable")
        }
        var unverified = Outcome(status: "failed", stop: "fill_unverified", detail: "Check \(Self.describe(node)) for a partial edit. The complete text could not be verified.")
        unverified.focus = element
        // An AX write addressed directly to a native field needs no keyboard activation.
        // A slow or failed response does not mean the app ignored the edit. Never replay it.
        let standardFinderWindow = bound.bundle == "com.apple.finder" && bound.panel == nil && bound.attachedSheet == nil
            && HandsAX.string(bound.window, kAXRoleAttribute) == "AXWindow"
            && HandsAX.string(bound.window, kAXSubroleAttribute) == "AXStandardWindow"
        if standardFinderWindow, node.role == "textbox" {
            guard keyboardFocus(bound).map({ CFEqual($0, element) }) == true, Self.selectedRange(element) != nil else {
                return focusFailure(bound, "Enter rename mode on the selected item before editing its name.")
            }
        }
        if backgroundOnly && (web || chrome || !valueSettable || keyboardWindow(bound)) {
            return Outcome(status: "not_run", stop: "background_unavailable")
        }
        if !web, !chrome, valueSettable {
            if !backgroundOnly && ((!liveInput && !labWindowFocus) || keyboardWindow(bound)) {
                gate.backgroundWork(in: nil)
                if gate.recentInput, gate.pauseByYou(.key) { return Outcome(status: "not_run", interrupted: true) }
                guard gate.isRunning, owns(element, in: bound) else { return focusFailure(bound) }
                AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                settle.wait(quiet: quiet)
            }
            guard owns(element, in: bound), editableWindow(bound),
                  HandsAX.node(element)?.secure == false, gate.isRunning else { return focusFailure(bound) }
            let before = Self.readBack(element)
            guard gate.isRunning, owns(element, in: bound), HandsAX.node(element)?.secure == false,
                  editableWindow(bound) else { return focusFailure(bound) }
            if let failure = checkApproval() { return failure }
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            if before == text { return Outcome(effect: "confirmed", focus: element) }
            _ = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, text as CFString)
            settle.wait(quiet: quiet)
            if bound.panel != nil {
                guard settledEdit(element, editor: element, bound: bound, settle: settle,
                                  expected: text, before: before, formatted: formatted) != nil else { return unverified }
            } else {
                // Read the same background editor again if its AX value is
                // late. Never focus it or replay a write to get confirmation.
                let confirmed = settle.reconcile {
                    guard gate.isRunning, owns(element, in: bound), editableWindow(bound),
                          let field = HandsAX.node(element), !field.secure, field.fingerprint == node.fingerprint else { return nil }
                    return matchesFill(Self.readBack(element), before: before) ? "value_changed" : nil
                }
                guard confirmed != nil else { return unverified }
            }
            var done = Outcome(effect: "confirmed", evidence: "value_changed")
            done.focus = element
            return done
        }
        gate.backgroundWork(in: nil)
        if gate.recentInput, gate.pauseByYou(.key) { return Outcome(status: "not_run", interrupted: true) }
        guard keyboardWindow(bound), gate.isRunning, owns(element, in: bound) else { return focusFailure(bound) }
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        settle.wait(quiet: quiet)
        guard let editor = awaitFocus(element, bound: bound, settle: settle) else {
            return keyboardMenu(bound) ?? focusFailure(bound)
        }
        if let blocked = inputBlocker(editor, bound) { return blocked }
        let readable = Self.readBack(element)
        let current = readable ?? ""
        if web, readable == nil {
            return Outcome(status: "failed", stop: "fill_unverified", detail: "The field value is unreadable. No text was sent.")
        }
        if readable == text { return Outcome(effect: "noop", focus: editor) }
        var selected = web && readable == ""
        // Selecting by range needs the text length. An unreadable field needs keyboard selection.
        if !selected, readable != nil, settable(element, kAXSelectedTextRangeAttribute) {
            var range = CFRange(location: 0, length: current.utf16.count)
            if let value = AXValueCreate(.cfRange, &range) {
                guard readyForInput(editor, bound), owns(element, in: bound) else { return focusFailure(bound) }
                let result = AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value)
                selected = selectionSettled("0:\(current.utf16.count)", in: element, editor: editor, bound: bound, settle: settle)
                if !selected && axDone(result) {
                    return Outcome(status: "failed", stop: "fill_unverified", detail: "The selection could not be verified. No text was sent.")
                }
            }
        }
        if !web, !chrome, selected, settable(element, kAXSelectedTextAttribute) {
            guard readyForInput(editor, bound), owns(element, in: bound) else { return focusFailure(bound) }
            _ = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
            settle.wait(quiet: quiet)
            let confirmed = settle.reconcile {
                guard gate.isRunning, owns(element, in: bound),
                      let field = HandsAX.node(element), !field.secure else { return nil }
                return matchesFill(Self.readBack(element), before: readable) ? "value_changed" : nil
            }
            guard owns(element, in: bound), confirmed != nil else { return unverified }
            var done = Outcome(effect: "confirmed", evidence: "value_changed")
            done.focus = editor
            return done
        }
        guard canPost else { return unverified }
        if HandsGuard.secureInputOn { return Outcome(status: "not_run", stop: "secure_input") }
        func lostFocus(partial: Bool = false) -> Outcome? {
            guard owns(element, in: bound) else {
                return focusFailure(bound, "Foveo stopped filling the field. Check for a partial edit.")
            }
            return inputBlocker(editor, bound, partial: partial)
        }
        if let lost = lostFocus() { return lost }
        if !selected, let (code, flags) = HandsSynthetic.parse("Meta+a") {
            guard gate.isRunning else { return Outcome(status: "not_run", interrupted: true) }
            if let down = synthetic.key(code, down: true, flags: flags) { post(down, pid: bound.pid) }
            // A press already sent gets its release, whatever happens in between.
            if let up = synthetic.key(code, down: false, flags: flags) { post(up, pid: bound.pid) }
            Thread.sleep(forTimeInterval: 0.03)
        }
        if let lost = lostFocus() { return lost }
        if let readable, !readable.isEmpty,
           !selectionSettled("0:\(readable.utf16.count)", in: element, editor: editor, bound: bound, settle: settle) {
            if let blocked = keyboardMenu(bound) { return blocked }
            return Outcome(status: "failed", stop: "fill_unverified", detail: "The complete selection could not be verified. No text was sent.")
        }
        if let failure = checkApproval() { return failure }
        if web, Self.readBack(element) != readable { return unverified }
        if text.isEmpty {
            if let blocked = inputBlocker(editor, bound) { return blocked }
            guard gate.isRunning else { return Outcome(status: "unknown", interrupted: true) }
            if let (code, flags) = HandsSynthetic.parse("Backspace") {
                if let down = synthetic.key(code, down: true, flags: flags) { post(down, pid: bound.pid) }
                if let up = synthetic.key(code, down: false, flags: flags) { post(up, pid: bound.pid) }
            }
        } else {
            if let stopped = postText(text, editor: editor, bound: bound) { return stopped }
        }
        settle.wait(quiet: quiet)
        if let lost = lostFocus(partial: true) { return lost }
        // Read back what the field now holds, every character of it.
        let after: String?
        if web {
            after = settledEdit(element, editor: editor, bound: bound, settle: settle,
                                expected: text, before: readable, formatted: formatted)
        } else if richTextArea {
            var settled: String? = Self.readBack(element)
            if !matchesFill(settled, before: readable) {
                let deadline = ProcessInfo.processInfo.systemUptime + 0.35
                while gate.isRunning, !gate.recentInput, readyForInput(editor, bound),
                      ProcessInfo.processInfo.systemUptime < deadline {
                    settle.wait(quiet: 0.02, cap: 0.04)
                    settled = Self.readBack(element)
                    if matchesFill(settled, before: readable) { break }
                }
            }
            after = settled
        } else {
            after = Self.readBack(element)
        }
        guard matchesFill(after, before: readable) else { return unverified }
        var done = Outcome(effect: "confirmed", evidence: "value_changed")
        done.focus = element
        return done
    }
}
