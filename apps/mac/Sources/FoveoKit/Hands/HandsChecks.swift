import AppKit
import ApplicationServices

/// Whether Return (Enter, with or without modifiers) would send, submit, pay or delete where it lands on the
/// Mac, read from what has focus when the step runs. Return on a drawing canvas, in a document or in a
/// search field is ordinary input; Return in a message composer, or with Send as the default button, asks
/// the person first.
struct HandsReturnContext: Equatable {
    /// The focused element's short role, or nil when nothing readable has focus.
    var focusRole: String?
    var focusName = ""
    var focusPlaceholder = ""
    /// The default button of the focused window or one of its sheets (what Return presses there).
    var defaultButton: String?
    /// An enabled send, post or delete button in the focused window or sheet, looked for only when a text
    /// field has focus.
    var submitButton: String?
    var bundle = ""

    /// Apps where Return in any text field sends what is typed.
    static let chatApps: Set<String> = [
        "com.apple.MobileSMS", "com.apple.iChat", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "net.whatsapp.WhatsApp",
        "desktop.WhatsApp", "ru.keepcoder.Telegram", "org.telegram.desktop", "org.whispersystems.signal-desktop",
        "com.microsoft.teams", "com.microsoft.teams2", "com.facebook.archon", "com.facebook.archon.developerID",
        "com.readdle.smartemail-Mac", "us.zoom.xos",
    ]

    /// Words that name a field whose Return sends it.
    static let composerWords: Set<String> = ["message", "messages", "imessage", "reply", "comment", "chat", "compose", "write", "tweet", "dm"]

    static let composerRoles: Set<String> = ["textbox", "combobox"]
    static let pressRoles: Set<String> = ["button", "link", "menuitem"]

    private static func submits(_ name: String?) -> Bool {
        HandsRules.words(name ?? "").contains(where: HandsRules.submitWords.contains)
    }

    /// Why Return asks first here, in one sentence for the pill and the agent, or nil when it does not.
    var why: String? {
        if let role = focusRole, Self.pressRoles.contains(role), Self.submits(focusName) {
            return "Return would activate \"\(HandsAX.clean(focusName, 40))\", which sends, pays or deletes."
        }
        if let button = defaultButton, Self.submits(button) {
            return "Return presses \"\(HandsAX.clean(button, 40))\", the default button here."
        }
        // A search field runs a search: never a composer, whatever app it is in.
        guard let role = focusRole, Self.composerRoles.contains(role) else { return nil }
        if Self.chatApps.contains(bundle) { return "Return sends what is typed here." }
        let words = HandsRules.words(focusName + " " + focusPlaceholder)
        if words.contains(where: Self.composerWords.contains) {
            return "Return can send what is typed in \"\(HandsAX.clean(focusName.isEmpty ? focusPlaceholder : focusName, 40))\"."
        }
        if let button = submitButton {
            return "Return can submit this field with \"\(HandsAX.clean(button, 40))\"."
        }
        return nil
    }

    /// Reads the context from the app, on the thread that may ask it (see `HandsMacExecutor.onOwner`).
    /// `target`: the element a key step names, if any. Return goes there only if focus moves to it, so the
    /// element that has focus now is read too, and either one that sends makes the step ask.
    static func read(pid: pid_t, window: AXUIElement, target: AXUIElement?, bundle: String) -> HandsReturnContext {
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app)
        let current = HandsAX.attribute(app, kAXFocusedUIElementAttribute).flatMap {
            CFGetTypeID($0 as CFTypeRef) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
        }
        let named = read(focused: target ?? current, window: window, bundle: bundle)
        guard named.why == nil, let target, let current, !CFEqual(target, current) else { return named }
        let now = read(focused: current, window: window, bundle: bundle)
        return now.why == nil ? named : now
    }

    private static func read(focused: AXUIElement?, window: AXUIElement, bundle: String) -> HandsReturnContext {
        var context = HandsReturnContext(bundle: bundle)
        var scope = window
        if let focused, let node = HandsAX.node(focused) {
            context.focusRole = node.role
            context.focusName = node.name
            context.focusPlaceholder = HandsAX.string(focused, kAXPlaceholderValueAttribute) ?? ""
            // A field in a sheet answers to the sheet's buttons.
            var element: AXUIElement? = focused
            for _ in 0..<40 {
                guard let current = element else { break }
                if HandsAX.string(current, kAXRoleAttribute) == "AXSheet" { scope = current; break }
                element = HandsAX.attribute(current, kAXParentAttribute).flatMap {
                    CFGetTypeID($0 as CFTypeRef) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
                }
            }
        }
        let sheets = HandsAX.attribute(window, "AXSheets") as? [AXUIElement] ?? []
        for holder in [scope, window] + sheets {
            guard let button = HandsAX.attribute(holder, kAXDefaultButtonAttribute),
                  CFGetTypeID(button as CFTypeRef) == AXUIElementGetTypeID(), let node = HandsAX.node(button as! AXUIElement) else { continue }
            context.defaultButton = node.name
            if submits(node.name) { break }
        }
        if let role = context.focusRole, composerRoles.contains(role) {
            HandsAX.walk(scope, budget: 0.2, maxNodes: 2500) { node, _, _ in
                if node.role == "button", node.enabled, submits(node.name) { context.submitButton = node.name }
                return context.submitButton == nil
            }
        }
        return context
    }
}

/// What a step can be seen to change in the app: focus, the focused value, the window's title, its sheets
/// and the app's windows. A synthetic key or gesture is "confirmed" only when one of these changed; an
/// AXObserver notification alone is not proof (canvases and editors post them all the time).
struct HandsObserved: Equatable {
    /// nil: that read failed (the app did not answer), which is never taken for a change.
    var focus: String? = ""
    var value: String? = ""
    var title: String? = ""
    var sheets: Int? = 0
    var windows: Int? = 0
    /// The window's static text (a calculator's display, a status line), so a key that changes only what
    /// is shown still reads as a change.
    var texts: String? = ""

    /// One attribute: its value, nothing when the element has none, or nil when the read itself failed.
    private enum Read { case value(CFTypeRef), none, failed }

    private static func read(_ element: AXUIElement, _ attribute: String) -> Read {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute as CFString, &value) {
        case .success: return value.map { .value($0) } ?? .none
        case .noValue, .attributeUnsupported: return .none
        default: return .failed
        }
    }

    /// Read on the owner thread.
    static func read(pid: pid_t, window: AXUIElement) -> HandsObserved {
        var out = HandsObserved()
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app)
        switch read(app, kAXFocusedUIElementAttribute) {
        case .value(let focused) where CFGetTypeID(focused) == AXUIElementGetTypeID():
            if let node = HandsAX.node(focused as! AXUIElement) {
                out.focus = node.fingerprint + "#\(CFHash(node.element))"
                // Long documents are compared by length and both ends, never kept whole.
                let value = node.valueText ?? ""
                out.value = "\(value.count):\(value.prefix(200)):\(value.suffix(200))"
            } else {
                out.focus = nil
                out.value = nil
            }
        case .failed: (out.focus, out.value) = (nil, nil)
        default: break
        }
        switch read(window, kAXTitleAttribute) {
        case .value(let title): out.title = title as? String ?? ""
        case .none: out.title = ""
        case .failed: out.title = nil
        }
        switch read(window, "AXSheets") {
        case .value(let sheets): out.sheets = (sheets as? [AXUIElement])?.count ?? 0
        case .none: out.sheets = 0
        case .failed: out.sheets = nil
        }
        switch read(app, kAXWindowsAttribute) {
        case .value(let windows): out.windows = (windows as? [AXUIElement])?.count ?? 0
        case .none: out.windows = 0
        case .failed: out.windows = nil
        }
        out.texts = texts(in: window)
        return out
    }

    /// The window's static text values, in order, briefly: nil when the walk was cut short or a node could not
    /// be read, since a partial read is never taken for a change.
    static func texts(in window: AXUIElement) -> String? {
        var parts = [String]()
        let cut = HandsAX.walk(window, budget: 0.12, maxNodes: 1500, strict: true) { node, _, _ in
            if node.axRole == "AXStaticText", let value = node.valueText, !value.isEmpty { parts.append(String(value.prefix(200))) }
            return true
        }
        return cut ? nil : parts.joined(separator: "\u{1F}")
    }

    /// The effect a synthetic step reports: confirmed when something was read both times and changed,
    /// otherwise sent (the input went out; check it with a look, with an image for canvases).
    static func effect(before: HandsObserved?, after: HandsObserved?) -> String {
        guard let before, let after else { return "sent" }
        func changed<T: Equatable>(_ a: T?, _ b: T?) -> Bool { a != nil && b != nil && a != b }
        let moved = changed(before.focus, after.focus) || changed(before.value, after.value) || changed(before.title, after.title)
            || changed(before.sheets, after.sheets) || changed(before.windows, after.windows) || changed(before.texts, after.texts)
        return moved ? "confirmed" : "sent"
    }
}
