import AppKit
import ApplicationServices

extension HandsMacExecutor {
    // MARK: Checks

    /// Read every 100 ms until the check holds or within_ms (3 s by default, at most 10 s) runs out; a Stop or
    /// Pause ends it at once. Off the owner thread: each reading hops there.
    func check(_ expect: JSONObject, node: HandsNode?, bound: Bound) -> String? { checking(expect, node: node, bound: bound).failed }

    /// The check as `check` reads it, and whether it ended early because the plan was paused or stopped (so a
    /// Resume that lands right after is never mistaken for the check's answer).
    func checking(_ expect: JSONObject, node: HandsNode?, bound: Bound, expires: TimeInterval = .infinity) -> (failed: String?, interrupted: Bool) {
        let remaining = expires - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { return ("Timed out.", false) }
        let within = min(Double(min(max(expect["within_ms"] as? Int ?? 3000, 0), 10_000)) / 1000, remaining)
        let result = Self.poll(within: within, observe: { let now = gate.observe(); return (now.state == .running, now.pauses) }) {
            Self.onOwner(bound.pid, { checkNow(expect, node: node, bound: bound) })
        }
        if result.failed == nil, ProcessInfo.processInfo.systemUptime >= expires {
            return ("Timed out.", false)
        }
        return result
    }

    /// Read until `read` returns nil (the check holds) or `within` seconds run out. A check still false when
    /// any Pause came while it ran (even one Resumed already, or one that let the budget run out) or the plan
    /// stopped is `interrupted`, never a failed check. `observe` reads the gate's state and its Pause and Resume
    /// count in one step, so no Pause can slip between two reads.
    static func poll(within: TimeInterval, observe: () -> (running: Bool, pauses: Int64),
                     sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
                     read: () -> String?) -> (failed: String?, interrupted: Bool) {
        let end = ProcessInfo.processInfo.systemUptime + within
        let before = observe().pauses
        // One read of both: the gate changes its state and its count in the same atomic step.
        func interrupted() -> Bool {
            let now = observe()
            return now.pauses != before || !now.running
        }
        while true {
            guard let failed = read() else { return (nil, false) }
            guard !interrupted() else { return (failed, true) }
            let left = end - ProcessInfo.processInfo.systemUptime
            guard left > 0 else { return (failed, false) }
            // Never past the budget: the last reading starts before it runs out.
            sleep(min(0.1, left))
            guard ProcessInfo.processInfo.systemUptime < end else { return (failed, interrupted()) }
        }
    }

    /// The window's page, if it shows one: the first AXWebArea under it.
    static func webArea(_ window: AXUIElement) -> AXUIElement? {
        var found: AXUIElement?
        HandsAX.walk(window, budget: 0.1, maxNodes: 800) { node, _, _ in
            if node.axRole == "AXWebArea" { found = node.element }
            return found == nil
        }
        return found
    }

    /// The window's document path or current page URL (from AXDocument, AXURL, or AXWebArea AXURL).
    static func documentAddress(of bound: Bound, page: AXUIElement? = nil) -> String {
        if let doc = HandsAX.string(bound.window, "AXDocument"), !doc.isEmpty { return doc }
        if let url = (HandsAX.attribute(bound.window, "AXURL") as? URL)?.absoluteString, !url.isEmpty { return url }
        let web = page ?? webArea(bound.window)
        if let url = (web.flatMap { HandsAX.attribute($0, "AXURL") as? URL })?.absoluteString, !url.isEmpty { return url }
        return ""
    }

    func checkNow(_ expect: JSONObject, node: HandsNode?, bound: Bound) -> String? {
        let unreadable = "Foveo could not read the whole window (or the scope is gone), so it cannot tell."
        if let visible = expect["visible"] as? JSONObject {
            switch presenceNow(visible, bound) {
            case .present: break
            case .absent: return "Expected a matching control to be visible."
            case .unknown: return "Expected a matching control to be visible. \(unreadable)"
            }
        }
        if let gone = expect["gone"] as? JSONObject {
            switch presenceNow(gone, bound) {
            case .absent: break
            case .present: return "Expected a matching control to be gone."
            case .unknown: return "Expected a matching control to be gone. \(unreadable)"
            }
        }
        let mode = HandsText.Mode(expect["match"])
        // A check must name something to check: a match or a time limit alone holds nothing.
        guard ["visible", "gone", "text", "url", "value"].contains(where: { expect[$0] != nil }) else {
            return "The check names nothing to check (visible, gone, text, url or value)."
        }
        if let text = expect["text"] as? String {
            var found = false
            let cut = HandsAX.walk(bound.window, budget: 0.4) { node, _, _ in
                if HandsText.matches(node.name, text, mode: mode) || HandsText.matches(node.valueText ?? "", text, mode: mode) { found = true }
                return !found
            }
            if !found { return cut ? "The window does not show that text as far as Foveo could read. \(unreadable)" : "The window does not show that text." }
        }
        if let url = expect["url"] as? String {
            // A page still loading is not at its address yet.
            let page = Self.webArea(bound.window)
            if let page, (HandsAX.attribute(page, "AXLoaded") as? Bool) == false { return "The page is still loading." }
            let document = Self.documentAddress(of: bound, page: page)
            let at = expect["match"] == nil ? document.contains(url) : HandsText.matches(document, url, mode: mode)
            if !at { return "The window's document is not at that address." }
        }
        if let value = expect["value"] as? String {
            // The control named in the check, else the step's own: never whatever happens to have focus.
            var element = node?.element
            if let target = expect["target"] as? JSONObject {
                switch resolveNow(target, in: bound) {
                case .node(let found, _): element = found.element
                case .failed(let reason, _): return reason == "ambiguous_target" ? "Two or more controls match the check's target." : "The check's target is not in the window."
                }
            }
            guard let element else { return "expect.value needs a target." }
            // An unreadable value is never taken for an empty one.
            guard let current = Self.readBack(element) else { return "Foveo could not read the value." }
            if !HandsText.matches(current, value, mode: mode) {
                let comparison = mode == .exact ? "normalized exact" : mode.rawValue
                return "The value (\(current.count) characters) does not match what was expected (\(comparison) \(value.count) characters)."
            }
        }
        return nil
    }

    /// A text field's whole value as it reads now: AXValue, or, where a web field leaves that empty, its
    /// characters read by range. Nil when neither can be read.
    static func readBack(_ element: AXUIElement) -> String? {
        guard let node = HandsAX.node(element), !node.secure else { return nil }
        let value = node.value as? String ?? HandsAX.string(element, kAXValueAttribute)
        if let value, !value.isEmpty { return value }
        if let count = (HandsAX.attribute(element, kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue, count > 0 {
            var range = CFRange(location: 0, length: count)
            if let wanted = AXValueCreate(.cfRange, &range) {
                var text: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, wanted, &text) == .success,
                   let string = text as? String { return string }
            }
            // It says it holds characters, and they could not be read: not empty, unknown.
            return nil
        }
        return value
    }
}
