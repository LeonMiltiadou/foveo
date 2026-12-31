import AppKit
import ApplicationServices
import ScreenCaptureKit

@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

/// One accessibility element as Hands sees it: read in a single batched call, never written into.
struct HandsNode {
    let element: AXUIElement
    let axRole: String
    let subrole: String
    let role: String
    let name: String
    let value: Any?
    let enabled: Bool
    let focused: Bool
    let frame: CGRect?
    let identifier: String
    let children: [AXUIElement]
    let titleElement: AXUIElement?
    /// Its title, description and tooltip together: a menu item or icon button may say "Delete" in any of
    /// them, so the risk tier reads all three, not only the name shown.
    var said: String = ""
    /// Its children could not be read (an error, not an empty list): a walk that must be complete is not.
    var childrenFailed = false
    /// Reading AXValue returned a real Accessibility error (not merely noValue/attributeUnsupported).
    var valueReadFailed = false
    var visibleSubset = false
    /// Selection is independent of keyboard focus and checkbox state.
    var selected = false
    var selectedChildren: [AXUIElement] = []
    /// A failed read cannot establish that a suggestion is passive. Unsupported
    /// attributes and absent values are normal on non-selectable elements.
    var focusOrSelectionFailed = false

    /// AppKit can put a static label inside an unclassified wrapper that mirrors
    /// its value. Follow the child for a name, never the wrapper's raw value.
    var wrapsListLabel: Bool {
        !secure && !focused && (role == "group" || (role.isEmpty && children.count == 1))
    }

    /// Keep the row as the addressable item. Only its own repeated label is redundant.
    func repeatsListLabel(in parents: [HandsNode]) -> Bool {
        guard !secure, !focused, !selected, ["cell", "text", "img", "heading"].contains(role) || wrapsListLabel else { return false }
        let label = name.isEmpty && wrapsListLabel ? valueText ?? "" : name
        guard !label.isEmpty, valueText == nil || valueText == label else { return false }
        for parent in parents.reversed() {
            if ["row", "cell"].contains(parent.role) { return parent.name == label }
            if !parent.wrapsListLabel { break }
        }
        return false
    }

    // A role description can be supplied by a web page. It can suggest what to
    // hide in browser chrome, but must never override the role used for actions.
    var describedAsTab = false
    var sensitiveLabel = false
    var secure: Bool { sensitiveLabel || Self.secureRole(axRole, subrole) }

    static func secureRole(_ role: String, _ subrole: String) -> Bool {
        role == "AXSecureTextField" || subrole == "AXSecureTextField"
    }

    var valueText: String? {
        guard !secure else { return nil }
        if let text = value as? String { return text }
        if let number = value as? NSNumber, !HandsValidator.isBool(number) { return number.stringValue }
        return nil
    }

    /// 0 or 1 for checkboxes, switches and radio buttons.
    var checked: Bool? {
        guard ["checkbox", "switch", "radio"].contains(role) else { return nil }
        // Some web controls expose the AX value as text. Mixed and unreadable
        // states are neither on nor off. Never guess which way a press would go.
        if let number = value as? NSNumber {
            return number == 1 ? true : number == 0 ? false : nil
        }
        switch (value as? String)?.lowercased() {
        case "1", "true": return true
        case "0", "false": return false
        default: return nil
        }
    }

    /// The whole identity (names are already capped at 200 characters): refs are found again by it, so two
    /// controls that differ only late in their names are never taken for one another. Ephemeral AppKit `_NS:`
    /// identifiers on named list/browser rows are omitted so row recycling does not break identity.
    var fingerprint: String {
        let stableId = ["AXRow", "AXCell", "AXLayoutItem"].contains(axRole) && !name.isEmpty && identifier.hasPrefix("_NS:") ? "" : identifier
        return [axRole, subrole, stableId, name].joined(separator: "|")
    }

    /// A tile in a collection or gallery (Freeform's boards, a photo grid). SwiftUI often reports these as
    /// AXEnabled false although they select and open, so a disabled tile is still pressed. A disabled button
    /// is not one.
    var selectableTile: Bool { ["AXCell", "AXGroup", "AXLayoutItem"].contains(axRole) }

    /// Disabled in a way that should stop a step: every control except a selectable tile.
    var refuses: Bool { !enabled && !selectableTile }
}

/// Reads the accessibility tree with short messaging timeouts and a wall budget, so a slow or hung app
/// can never hold a plan or a look: past the budget the outline is marked partial.
enum HandsAX {
    static let timeout: Float = 0.25
    static let wakeTimeout: Float = 0.6

    static let interactive: Set<String> = [
        "button", "link", "textbox", "searchbox", "checkbox", "switch", "radio", "combobox", "slider", "tab",
        "menuitem", "spinbutton", "date", "row", "cell", "disclosure", "colorwell",
    ]
    static let context: Set<String> = ["window", "dialog", "toolbar", "tablist", "group", "list", "table", "tree", "heading", "menu", "document"]

    private static let attributes = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
        kAXPlaceholderValueAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXPositionAttribute,
        kAXSizeAttribute, kAXIdentifierAttribute, "AXVisibleChildren", kAXChildrenAttribute, kAXTitleUIElementAttribute,
        kAXHelpAttribute, kAXRoleDescriptionAttribute, kAXSelectedAttribute, kAXSelectedChildrenAttribute, kAXSelectedRowsAttribute,
        "AXDOMIdentifier", "AXAutocompleteValue",
    ] as [CFString]

    /// Names for the window buttons and other controls that carry only a subrole.
    static let subroleNames: [String: String] = [
        "AXCloseButton": "Close", "AXClearButton": "Clear", "AXMinimizeButton": "Minimize", "AXZoomButton": "Zoom",
        "AXFullScreenButton": "Full Screen", "AXSortButton": "Sort", "AXIncrementArrow": "Increment",
        "AXDecrementArrow": "Decrement", "AXSearchField": "Search", "AXToolbarButton": "Toolbar",
    ]

    /// True when an ancestor chain (nearest-first; stops at window/sheet/popover/web boundaries)
    /// places a control inside an editable text, path, combo, or search field.
    static func isInsideTextField(ancestors: [(axRole: String, subrole: String)]) -> Bool {
        for ancestor in ancestors {
            if ["AXWindow", "AXSheet", "AXPopover", "AXWebArea"].contains(ancestor.axRole) { break }
            if ["AXTextField", "AXComboBox"].contains(ancestor.axRole) || ancestor.subrole == "AXSearchField" {
                return true
            }
        }
        return false
    }

    /// True when a button is an inline field clear button (such as PathTextField's ⊗ or NSSearchField's clear control)
    /// rather than a window or dialog close control. Matches both buttons inside a text/combo/search field
    /// and the clear button placed as a sibling adjacent to `PathTextField` inside a `Go to Folder` dialog.
    static func isFieldClearButton(axRole: String, subrole: String, name: String, identifier: String = "",
                                   ancestors: [(axRole: String, subrole: String)],
                                   adjacentToPathField: Bool = false) -> Bool {
        guard axRole == "AXButton" else { return false }
        if subrole == "AXClearButton" { return true }
        guard isInsideTextField(ancestors: ancestors) || adjacentToPathField else { return false }
        if subrole == "AXCloseButton" { return true }
        let idLower = identifier.lowercased()
        if idLower.contains("clear") || idLower.contains("cancel") { return true }
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.isEmpty || lower == "close" || lower == "cancel" || lower == "clear"
    }

    /// True when a container (such as Finder's or AppKit's `Go to Folder` sheet/dialog) holds a sibling
    /// `PathTextField` / Go to Folder field beside this button.
    static func isAdjacentToPathField(containerRole: String, containerSubrole: String, containerTitle: String,
                                      siblingFields: [(axRole: String, name: String, identifier: String)]) -> Bool {
        if containerRole == "AXWindow", containerSubrole == "AXStandardWindow" { return false }
        let hasPathField = siblingFields.contains { field in
            guard ["AXTextField", "AXComboBox"].contains(field.axRole) else { return false }
            let idLower = field.identifier.lowercased()
            let nameLower = field.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return idLower.contains("pathtextfield") || idLower.contains("gotofolder") || idLower.contains("go_to_folder")
                || nameLower.contains("pathtextfield") || nameLower == "go to folder" || nameLower == "go to the folder"
        }
        if hasPathField { return true }
        let titleWords = HandsRules.words(containerTitle).joined(separator: " ")
        if titleWords == "go to folder" || titleWords == "go to the folder" {
            return siblingFields.contains { ["AXTextField", "AXComboBox"].contains($0.axRole) }
        }
        return false
    }

    /// Live AX check for a button placed as a sibling adjacent to `PathTextField` inside a `Go to Folder` dialog.
    /// Never matches a window's own `AXCloseButton` attribute.
    static func hasAdjacentPathField(_ element: AXUIElement) -> Bool {
        guard let container = parent(element),
              let containerRole = string(container, kAXRoleAttribute) else { return false }
        if let closeAttr = related(container, "AXCloseButton"), CFEqual(closeAttr, element) {
            return false
        }
        let containerSubrole = string(container, kAXSubroleAttribute) ?? ""
        if containerRole == "AXWindow", containerSubrole == "AXStandardWindow" { return false }
        let containerTitle = string(container, kAXTitleAttribute) ?? ""
        guard let children = attribute(container, kAXChildrenAttribute) as? [AXUIElement] else { return false }
        var fields = [(axRole: String, name: String, identifier: String)]()
        for sibling in children.prefix(16) where !CFEqual(sibling, element) {
            guard let sibRole = string(sibling, kAXRoleAttribute),
                  ["AXTextField", "AXComboBox"].contains(sibRole) else { continue }
            let sibID = string(sibling, kAXIdentifierAttribute) ?? ""
            let sibName = string(sibling, kAXTitleAttribute)
                ?? string(sibling, kAXDescriptionAttribute)
                ?? string(sibling, kAXPlaceholderValueAttribute)
                ?? ""
            fields.append((sibRole, sibName, sibID))
        }
        return isAdjacentToPathField(containerRole: containerRole, containerSubrole: containerSubrole,
                                     containerTitle: containerTitle, siblingFields: fields)
    }

    /// Normalizes inline field clear-button labels so agents never mistake a text/path field's ⊗ button
    /// for a window or dialog "Close" button.
    static func normalizedButtonLabel(axRole: String, subrole: String, name: String, identifier: String = "",
                                      ancestors: [(axRole: String, subrole: String)],
                                      adjacentToPathField: Bool = false) -> String {
        guard isFieldClearButton(axRole: axRole, subrole: subrole, name: name, identifier: identifier,
                                 ancestors: ancestors, adjacentToPathField: adjacentToPathField) else {
            return name
        }
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.isEmpty || lower == "close" || lower == "cancel" || lower == "clear" {
            return "Clear"
        }
        return name
    }

    /// Role descriptions that only restate the role ("text field"): never a name.
    static let genericRoleDescriptions: Set<String> = [
        "text field", "text entry area", "search text field", "secure text field", "combo box", "text", "editable text",
        "text area", "search field", "pop up button", "field",
    ]

    /// An identifier worth reading as a name: written by the app's developer, not one AppKit made up ("_NS:123")
    /// or a bare number or id.
    static func meaningfulIdentifier(_ identifier: String) -> Bool {
        let trimmed = identifier.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 3, trimmed.count <= 80, !trimmed.hasPrefix("_NS:"),
              trimmed.contains(where: \.isLetter) else { return false }
        // A UUID or a long hex run names nothing a person would recognize.
        return trimmed.range(of: #"^[0-9A-Fa-f-]{16,}$"#, options: .regularExpression) == nil
    }

    /// The name a control shows or says: its title, its description, the label beside it, its text, its
    /// placeholder, then its tooltip (AXHelp). A text or combo box with none of those is named by its identifier,
    /// then a role description that says more than its role ("address and search bar"). Last, what its subrole
    /// says it is. Icon-only buttons usually carry only the tooltip or the subrole.
    static func label(title: String?, description: String?, titleText: String?, value: Any?, placeholder: String?,
                      help: String?, axRole: String, subrole: String, identifier: String = "", roleDescription: String? = nil) -> String {
        let text: (String?) -> String? = { $0.map { clean($0) }.flatMap { $0.isEmpty ? nil : $0 } }
        if let name = text(title) ?? text(description) ?? text(titleText) { return name }
        if axRole == "AXStaticText", let name = text(value as? String) { return name }
        let field = ["AXTextField", "AXTextArea", "AXComboBox"].contains(axRole)
        if field, let name = text(placeholder) { return name }
        if let name = text(help) { return name }
        if field {
            if meaningfulIdentifier(identifier) { return clean(identifier, 80) }
            if let described = text(roleDescription), !genericRoleDescriptions.contains(described.lowercased()) { return described }
        }
        return subroleNames[subrole] ?? ""
    }

    /// Maps an AX role to the short role names agents use on every surface.
    static func role(_ axRole: String, _ subrole: String) -> String {
        switch axRole {
        case "AXButton", "AXMenuButton": return subrole == "AXTabButton" ? "tab" : "button"
        case "AXPopUpButton", "AXComboBox": return "combobox"
        case "AXCheckBox": return subrole == "AXSwitch" || subrole == "AXToggle" ? "switch" : "checkbox"
        case "AXRadioButton": return subrole == "AXTabButton" ? "tab" : "radio"
        case "AXTextField": return subrole == "AXSearchField" ? "searchbox" : "textbox"
        case "AXSecureTextField": return "textbox"
        case "AXTextArea": return "textbox"
        case "AXLink": return "link"
        case "AXDateField", "AXDateTimeArea": return "date"
        case "AXSlider": return "slider"
        case "AXIncrementor": return "spinbutton"
        case "AXMenuItem", "AXMenuBarItem": return "menuitem"
        case "AXMenu": return "menu"
        case "AXRow", "AXLayoutRow": return "row"
        case "AXCell", "AXLayoutItem", "AXLayoutCell": return "cell"
        case "AXDisclosureTriangle": return "disclosure"
        case "AXColorWell": return "colorwell"
        case "AXSheet": return "dialog"
        case "AXWindow": return subrole == "AXDialog" || subrole == "AXSystemDialog" ? "dialog" : "window"
        case "AXToolbar": return "toolbar"
        case "AXTab": return "tab"
        case "AXTabGroup", "AXTabList": return "tablist"
        case "AXGroup", "AXSplitGroup", "AXRadioGroup": return "group"
        case "AXList": return "list"
        case "AXTable": return "table"
        case "AXOutline": return "tree"
        case "AXHeading": return "heading"
        case "AXWebArea": return "document"
        case "AXStaticText": return "text"
        case "AXImage", "AXCanvas": return "img"
        default: return ""
        }
    }

    static func setTimeout(_ element: AXUIElement, _ seconds: Float = timeout) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    /// Result of a bounded Accessibility action dispatch.
    /// Distinguishes clean completion from a local timeout (e.g. an AppKit modal alert or
    /// `NSSavePanel` sheet blocking `AXPress` synchronously) and caller abort (`gate.isStopped`).
    struct ActionResult: Equatable, Sendable {
        let error: AXError
        let timedOut: Bool
        let aborted: Bool

        /// True when the action succeeded, returned `cannotComplete` (control dismissed or opened a modal),
        /// or timed out locally after dispatch while the target app entered a modal loop.
        var mayHaveActed: Bool {
            !aborted && (error == .success || error == .cannotComplete || timedOut)
        }
    }

    private struct ActionElementBox: @unchecked Sendable {
        let element: AXUIElement
        let action: CFString
    }

    private final class ActionStateBox: @unchecked Sendable {
        enum State {
            case pending
            case started
            case cancelled
            case finished(AXError)
        }
        private let lock = NSLock()
        private var state: State = .pending

        /// Transitions `.pending -> .started`. Returns `false` if already cancelled before start.
        func markStartedIfPending() -> Bool {
            lock.withLock {
                guard case .pending = state else { return false }
                state = .started
                return true
            }
        }

        func finish(_ error: AXError) {
            lock.withLock {
                state = .finished(error)
            }
        }

        /// Attempts to cancel an unstarted worker. Returns finished error if already done,
        /// `cancelledBeforeStart: true` if prevented from running, or `false` if already in-flight.
        func cancelOrRead() -> (finished: AXError?, cancelledBeforeStart: Bool) {
            lock.withLock {
                switch state {
                case .finished(let err):
                    return (err, false)
                case .pending:
                    state = .cancelled
                    return (nil, true)
                case .cancelled:
                    return (nil, true)
                case .started:
                    return (nil, false)
                }
            }
        }

        func readFinished() -> AXError? {
            lock.withLock {
                if case .finished(let err) = state { return err }
                return nil
            }
        }
    }

    /// Dedicated concurrent queue so a hung synchronous modal `AXPress` (such as `NSSavePanel` Save)
    /// can never block `runQueue`, `sessionQueue`, `HandsHub`, or subsequent AX actions.
    private static let actionQueue = DispatchQueue(
        label: "foveo.hands.ax.action",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Executes `execute` on a dedicated non-blocking background queue and waits at most `timeout + grace`,
    /// polling `abort` so a Stop/takeover unwinds immediately without waiting out a hung modal action.
    /// Synchronized start/cancel state ensures an unstarted queued action never fires after abort or timeout.
    static func performActionBounded(
        timeout: TimeInterval = 1.5,
        grace: TimeInterval = 0.25,
        pollInterval: TimeInterval = 0.025,
        abort: () -> Bool = { false },
        execute: @escaping @Sendable () -> AXError
    ) -> ActionResult {
        if abort() {
            return ActionResult(error: .cannotComplete, timedOut: false, aborted: true)
        }
        let state = ActionStateBox()
        let done = DispatchSemaphore(value: 0)
        actionQueue.async {
            guard state.markStartedIfPending() else {
                done.signal()
                return
            }
            state.finish(execute())
            done.signal()
        }
        let totalWait = max(0.05, timeout) + max(0, grace)
        let deadline = ProcessInfo.processInfo.systemUptime + totalWait
        let sliceLimit = max(0.005, pollInterval)
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                let outcome = state.cancelOrRead()
                if let err = outcome.finished {
                    return ActionResult(error: err, timedOut: false, aborted: false)
                }
                return ActionResult(error: .cannotComplete, timedOut: true, aborted: outcome.cancelledBeforeStart)
            }
            if abort() {
                let outcome = state.cancelOrRead()
                if let err = outcome.finished {
                    return ActionResult(error: err, timedOut: false, aborted: false)
                }
                return ActionResult(error: .cannotComplete, timedOut: false, aborted: true)
            }
            let slice = min(sliceLimit, remaining)
            if done.wait(timeout: .now() + slice) == .success {
                if let err = state.readFinished() {
                    return ActionResult(error: err, timedOut: false, aborted: false)
                }
                return ActionResult(error: .cannotComplete, timedOut: false, aborted: true)
            }
        }
    }

    /// Deadlock-proof `AXUIElementPerformAction`: sets a bounded per-element messaging timeout and
    /// dispatches external-app actions on a dedicated concurrent queue with a bounded wait so a
    /// synchronous AppKit modal alert or `NSSavePanel` sheet can never stall the executor or Hub.
    static func performActionResult(
        _ element: AXUIElement,
        _ action: CFString,
        timeout: TimeInterval = 1.5,
        abort: () -> Bool = { false }
    ) -> ActionResult {
        if abort() {
            return ActionResult(error: .cannotComplete, timedOut: false, aborted: true)
        }
        let boundedTimeout = Float(max(0.1, timeout))
        // In-process Foveo windows (lab harness) run AX on the main thread; blocking the main thread
        // on a background worker that re-enters AppKit would deadlock, so execute directly there.
        if pid(element) == getpid(), Thread.isMainThread {
            AXUIElementSetMessagingTimeout(element, boundedTimeout)
            defer { AXUIElementSetMessagingTimeout(element, HandsAX.timeout) }
            let err = AXUIElementPerformAction(element, action)
            return ActionResult(error: err, timedOut: false, aborted: false)
        }
        let target = ActionElementBox(element: element, action: action)
        return performActionBounded(timeout: timeout, grace: 0.25, abort: abort) {
            AXUIElementSetMessagingTimeout(target.element, boundedTimeout)
            defer { AXUIElementSetMessagingTimeout(target.element, HandsAX.timeout) }
            return AXUIElementPerformAction(target.element, target.action)
        }
    }

    @discardableResult
    static func performAction(
        _ element: AXUIElement,
        _ action: CFString,
        timeout: TimeInterval = 1.5,
        abort: () -> Bool = { false }
    ) -> AXError {
        performActionResult(element, action, timeout: timeout, abort: abort).error
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> Any? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? { attribute(element, name) as? String }

    /// Reads an optional string attribute while distinguishing absent/unsupported (`ok: true, value: nil`)
    /// from an actual Accessibility error (`ok: false`).
    static func readString(_ element: AXUIElement, _ name: String) -> (value: String?, ok: Bool) {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
        case .success: return (value as? String, true)
        case .noValue, .attributeUnsupported: return (nil, true)
        default: return (nil, false)
        }
    }

    /// Gone from the app (closed window, removed control) rather than merely slow.
    static func isGone(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .invalidUIElement
    }

    /// Destroyed or explicitly detached from its parent hierarchy, while still
    /// treating transient Accessibility IPC timeouts as live (fail-closed).
    static func isDetachedOrGone(_ element: AXUIElement) -> Bool {
        var role: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .invalidUIElement {
            return true
        }
        var parent: CFTypeRef?
        let parentError = AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent)
        return parentError == .invalidUIElement || parentError == .noValue
    }

    static func windowID(_ element: AXUIElement) -> CGWindowID? {
        var id = CGWindowID(0)
        return _AXUIElementGetWindow(element, &id) == .success && id != 0 ? id : nil
    }

    /// True when `ancestor` is the element or one of its parents (a few dozen levels at most).
    static func isInside(_ element: AXUIElement, _ ancestor: AXUIElement, limit: Int = 64) -> Bool {
        var current: AXUIElement? = element
        for _ in 0..<limit {
            guard let here = current else { return false }
            if CFEqual(here, ancestor) { return true }
            guard let parent = attribute(here, kAXParentAttribute), CFGetTypeID(parent as CFTypeRef) == AXUIElementGetTypeID() else { return false }
            current = (parent as! AXUIElement)
        }
        return false
    }

    static func pid(_ element: AXUIElement) -> pid_t? {
        var pid = pid_t(0)
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }

    static func point(_ value: Any?) -> CGPoint? {
        guard let value, CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
    }

    static func size(_ value: Any?) -> CGSize? {
        guard let value, CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
    }

    private static func isError(_ value: Any?) -> Bool {
        guard let value, CFGetTypeID(value as CFTypeRef) == AXValueGetTypeID() else { return false }
        return AXValueGetType(value as! AXValue) == .axError
    }

    /// Every attribute Hands needs from one element, in one round trip.
    static func node(_ element: AXUIElement) -> HandsNode? {
        node(element, includeOffscreen: false)
    }

    /// A row's first descriptive cell often contains the only name macOS exposes.
    /// Only Finder uses an inline filename editor as the file row's label.
    /// Elsewhere follow passive labels only, never editor values.
    static func listLabel(_ children: [AXUIElement], finderRow: Bool = false) -> String? {
        var remaining = 10
        func read(_ items: [AXUIElement], depth: Int) -> String? {
            guard depth < 4 else { return nil }
            for child in items {
                guard remaining > 0 else { return nil }
                remaining -= 1
                guard let part = node(child, includeOffscreen: false, deriveLabel: false), !part.secure else { continue }
                if finderRow, part.axRole == "AXTextField", !part.childrenFailed, let filename = part.valueText, !filename.isEmpty {
                    return clean(filename)
                }
                if ["AXStaticText", "AXHeading"].contains(part.axRole), !part.name.isEmpty { return part.name }
                guard !part.childrenFailed, part.role == "cell" || part.wrapsListLabel else { continue }
                if !finderRow, !part.role.isEmpty, !part.name.isEmpty { return part.name }
                if let label = read(part.children, depth: depth + 1) { return label }
            }
            return nil
        }
        return read(children, depth: 0)
    }

    // Match field metadata only. Treat separators in developer identifiers like spaces.
    // A word like "card" in a page title or on a button must not hide the page.
    private static let privateField = try! NSRegularExpression(pattern:
        #"(?i)pass\W*(?:word|code|phrase)|one\W*time(?:\W*(?:code|password|passcode))?|[2m]\W*fa|(?:^|\W)t?otp(?:\b|code)|(?:verification|security|auth(?:entication)?)\W*code|"# +
        #"\b(?:pin|iban|ssn|pan|cv[cv]2?|csc|card|expiry|expiration|expires)\b|card\W*(?:holder|number|num|no\b|exp|code)|"# +
        #"\bcc\W*(?:num|name|exp|csc|cv[cv]|type|given|family|additional)|(?:exp|expiry|expiration)\W*(?:date|month|year)|\bmm\W*yy(?:yy)?\b|^\s*(?:mm|yy|yyyy)\s*$"#)

    // If a value cannot be checked for an echo, only a field label in
    // its entirety is safe. A label with extra text might include the value.
    private static let privateLabel = try! NSRegularExpression(pattern: #"\A(?:"# + privateField.pattern + #")\z"#)

    private static let wordBoundaries = [#"([a-z])([A-Z])"#, #"([A-Z])([A-Z][a-z])"#].map { try! NSRegularExpression(pattern: $0) }

    static func privateHint(_ hint: String) -> Bool {
        guard !hint.isEmpty else { return false }
        var text = hint.replacingOccurrences(of: "_", with: " ")
        for boundary in wordBoundaries {
            text = boundary.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: text.utf16.count), withTemplate: "$1 $2")
        }
        return privateField.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    static func isPrivateFieldMetadata(_ metadata: [String]) -> Bool {
        metadata.contains(where: privateHint)
    }

    static func isTabRoleDescription(_ roleDescription: String?) -> Bool {
        guard let raw = roleDescription?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return false }
        return ["tab", "pinned tab", "tab, pinned", "tab button"].contains(raw)
    }

    /// Sanitizes an enclosing `<label>` group's accessible name when a browser (such as Chromium)
    /// computes AccName by concatenating the label text with an embedded sensitive control's value.
    static func sanitizeLabelGroupName(_ groupName: String, passiveText: String?, childValues: [String]) -> String {
        let cleaned = clean(groupName)
        guard !cleaned.isEmpty, privateHint(cleaned) else { return groupName }
        let safePassive = passiveText.map { clean($0) }.flatMap { $0.isEmpty ? nil : $0 }
        for raw in childValues {
            let trimmed = clean(raw)
            if !trimmed.isEmpty, cleaned.contains(trimmed) {
                return safePassive ?? ""
            }
        }
        if let safePassive, cleaned != safePassive {
            return safePassive
        }
        if privateLabel.firstMatch(in: cleaned, range: NSRange(location: 0, length: cleaned.utf16.count)) == nil {
            return safePassive ?? ""
        }
        return groupName
    }

    private static let editableFieldAXRoles: Set<String> = [
        "AXTextField", "AXSecureTextField", "AXTextArea", "AXComboBox", "AXPopUpButton", "AXDateField", "AXDateTimeArea", "AXIncrementor",
    ]
    private static let labelStopAXRoles: Set<String> = [
        "AXWebArea", "AXWindow", "AXSheet", "AXPopover", "AXMenu", "AXToolbar", "AXTabGroup", "AXTable", "AXOutline",
    ]

    /// Collects passive static-text labels from an `AXTitleUIElement` (including Chromium's `<label>`
    /// `AXGroup` containers) without ever reading any editable control's value.
    private static func passiveLabelTexts(in container: AXUIElement, excluding field: AXUIElement) -> [String] {
        var out = [String]()
        var remaining = 16
        func visit(_ current: AXUIElement, depth: Int) {
            guard remaining > 0, depth <= 3, !CFEqual(current, field) else { return }
            remaining -= 1
            guard let curRole = string(current, kAXRoleAttribute),
                  !editableFieldAXRoles.contains(curRole),
                  !labelStopAXRoles.contains(curRole) else { return }
            if curRole == "AXStaticText" {
                if let text = string(current, kAXValueAttribute), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    out.append(text)
                }
            }
            if let title = string(current, kAXTitleAttribute), !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(title)
            }
            if let desc = string(current, kAXDescriptionAttribute), !desc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(desc)
            }
            if curRole != "AXStaticText", let kids = attribute(current, kAXChildrenAttribute) as? [AXUIElement] {
                for kid in kids.prefix(8) {
                    visit(kid, depth: depth + 1)
                }
            }
        }
        visit(container, depth: 0)
        return out
    }

    /// Only fall back to enclosing `<label>` group sibling text when the field has neither
    /// an explicit title/description nor `AXTitleUIElement` labels, so arbitrary group text
    /// (such as "We will send a one-time code" next to an "Email address" field) never overrides
    /// an explicitly named ordinary field.
    static func shouldReadEnclosingLabelFallback(field: Bool, alreadySensitive: Bool, titled: Bool, hasTitleElementLabels: Bool) -> Bool {
        field && !alreadySensitive && !titled && !hasTitleElementLabels
    }

    /// Reads passive sibling static text when a web field sits directly inside a single-field `<label>`
    /// wrapper (`AXGroup`) without an explicit `AXTitleUIElement` or `AXDescription`.
    private static func enclosingLabelTexts(for field: AXUIElement) -> [String] {
        guard let container = parent(field),
              let containerRole = string(container, kAXRoleAttribute),
              ["AXGroup", "AXGenericElement"].contains(containerRole),
              let siblings = attribute(container, kAXChildrenAttribute) as? [AXUIElement],
              siblings.count <= 4 else { return [] }
        var editableCount = 0
        var texts = [String]()
        for sibling in siblings {
            if CFEqual(sibling, field) {
                editableCount += 1
                continue
            }
            guard let sibRole = string(sibling, kAXRoleAttribute) else { continue }
            if editableFieldAXRoles.contains(sibRole) {
                editableCount += 1
                if editableCount > 1 { return [] }
                continue
            }
            if labelStopAXRoles.contains(sibRole) { return [] }
            if sibRole == "AXStaticText" {
                if let raw = string(sibling, kAXValueAttribute) ?? string(sibling, kAXTitleAttribute) {
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, trimmed.count <= 40 {
                        texts.append(trimmed)
                    }
                }
            }
        }
        guard editableCount == 1 else { return [] }
        return texts
    }

    private static func node(_ element: AXUIElement, includeOffscreen: Bool, deriveLabel: Bool = true) -> HandsNode? {
        var values: CFArray?
        let result = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values)
        guard result == .success, let array = values as? [Any], array.count == attributes.count else { return nil }
        func at(_ index: Int) -> Any? { isError(array[index]) ? nil : array[index] }
        guard let axRole = at(0) as? String else { return nil }
        let subrole = at(1) as? String ?? ""
        let visible = at(11) as? [AXUIElement]
        let useVisible = !includeOffscreen && visible?.isEmpty == false
        let children = (useVisible ? visible : at(12) as? [AXUIElement]) ?? []
        let titleElement = at(13).flatMap { CFGetTypeID($0 as CFTypeRef) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
        let mappedRole = role(axRole, subrole)
        let field = ["textbox", "searchbox", "combobox", "spinbutton", "date"].contains(mappedRole)
        // A field with its own title can still have a separate, more specific label.
        // An editor's value is never a label for another field.
        var labels = [String]()
        let titled = [at(2), at(3)].contains { !(($0 as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let titleElement, !CFEqual(titleElement, element), field || !titled {
            labels.append(contentsOf: passiveLabelTexts(in: titleElement, excluding: element))
        }
        let metadata = [2, 3, 5, 10, 14, 15, 19, 20].compactMap { at($0) as? String }
        var sensitive = field && isPrivateFieldMetadata(metadata + labels)
        if shouldReadEnclosingLabelFallback(field: field, alreadySensitive: sensitive, titled: titled, hasTitleElementLabels: !labels.isEmpty) {
            let siblingLabels = enclosingLabelTexts(for: element)
            if !siblingLabels.isEmpty {
                labels.append(contentsOf: siblingLabels)
                sensitive = isPrivateFieldMetadata(siblingLabels)
            }
        }
        let titleText = labels.first
        var name = label(title: at(2) as? String, description: at(3) as? String, titleText: titleText, value: at(4),
                         placeholder: at(5) as? String, help: at(14) as? String, axRole: axRole, subrole: subrole,
                         identifier: at(10) as? String ?? "", roleDescription: at(15) as? String)
        if axRole == "AXGroup", !name.isEmpty, privateHint(name), children.count <= 8 {
            var hasEditableChild = false
            var passiveParts = [String]()
            var childValues = [String]()
            for child in children {
                guard let childRole = string(child, kAXRoleAttribute) else { continue }
                if editableFieldAXRoles.contains(childRole) {
                    hasEditableChild = true
                    if let rawVal = string(child, kAXValueAttribute), !rawVal.isEmpty {
                        childValues.append(rawVal)
                    }
                } else if childRole == "AXStaticText" {
                    if let text = string(child, kAXValueAttribute) ?? string(child, kAXTitleAttribute),
                       !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        passiveParts.append(text)
                    }
                }
            }
            if hasEditableChild {
                let passive = passiveParts.isEmpty ? nil : passiveParts.joined(separator: " ")
                name = sanitizeLabelGroupName(name, passiveText: passive, childValues: childValues)
            }
        }
        if axRole == "AXButton" {
            let lowerName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let buttonID = at(10) as? String ?? ""
            let mayBeFieldClear = subrole == "AXClearButton" || subrole == "AXCloseButton"
                || lowerName.isEmpty || lowerName == "close" || lowerName == "cancel"
                || buttonID.lowercased().contains("clear")
            if mayBeFieldClear {
                var ancestors = [(axRole: String, subrole: String)]()
                var cur = parent(element)
                for _ in 0..<4 {
                    guard let up = cur, let upRole = string(up, kAXRoleAttribute) else { break }
                    let upSubrole = string(up, kAXSubroleAttribute) ?? ""
                    ancestors.append((upRole, upSubrole))
                    if ["AXWindow", "AXSheet", "AXPopover", "AXWebArea"].contains(upRole) { break }
                    cur = parent(up)
                }
                let adjacent = !isInsideTextField(ancestors: ancestors) && hasAdjacentPathField(element)
                name = normalizedButtonLabel(axRole: axRole, subrole: subrole, name: name, identifier: buttonID,
                                             ancestors: ancestors, adjacentToPathField: adjacent)
            }
        }
        if deriveLabel, axRole == "AXRow", let owner = pid(element), HandsWindows.bundleID(owner) == "com.apple.finder" {
            // The title element can belong to a nested cell instead of the row.
            name = listLabel(children, finderRow: true) ?? name
        } else if deriveLabel, name.isEmpty, ["AXRow", "AXCell", "AXLayoutItem"].contains(axRole) {
            name = listLabel(children) ?? ""
        }
        let frame: CGRect? = {
            guard let origin = point(at(8)), let size = size(at(9)) else { return nil }
            return CGRect(origin: origin, size: size)
        }()
        let password = HandsNode.secureRole(axRole, subrole)
        let secure = sensitive || password
        let said = [at(2), at(3), at(14)].compactMap { $0 as? String }.joined(separator: " ")
        // A visible subset cannot vouch for a failed full read. Leaves can legitimately
        // omit children, but a visible child contradicts an empty full list.
        func readFailed(_ index: Int) -> Bool {
            let value = array[index]
            guard isError(value) else { return false }
            var code = AXError.success
            guard AXValueGetValue(value as! AXValue, .axError, &code) else { return true }
            return code != .noValue && code != .attributeUnsupported
        }
        let childrenFailed = !useVisible && (readFailed(12)
            || (children.isEmpty && (visible?.isEmpty == false || readFailed(11)))
            || (at(12) != nil && !(array[12] is NSNull) && !(array[12] is [AXUIElement])))
        // A renderer may omit the control value from a batch as the page
        // becomes accessible. Ask that control directly before giving up.
        var value = at(4)
        var valueReadFailed = readFailed(4)
        if !password, sensitive || ["AXCheckBox", "AXRadioButton", "AXPopUpButton"].contains(axRole),
           value == nil || value is NSNull || value as? String == "" {
            if let direct = attribute(element, kAXValueAttribute) {
                value = direct
                valueReadFailed = false
            }
        }
        if secure {
            // Secure text controls may return bullets even if the name
            // echoes the original text. Never compare a label against a mask.
            let raw = clean(value as? String ?? (value as? NSNumber)?.stringValue ?? "")
            if raw.isEmpty || password {
                if privateLabel.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count)) == nil {
                    name = ""
                }
            } else if name.contains(raw) {
                name = ""
            }
        }
        var node = HandsNode(
            element: element, axRole: axRole, subrole: subrole, role: mappedRole,
            name: name, value: secure ? nil : value, enabled: (at(6) as? Bool) ?? true,
            focused: (at(7) as? Bool) ?? false, frame: frame, identifier: at(10) as? String ?? "",
            // Rich editors and pickers can repeat the value as static children.
            children: secure ? [] : children, titleElement: titleElement, said: secure ? name : said, sensitiveLabel: sensitive)
        node.describedAsTab = ["button", "radio", "row"].contains(mappedRole) && isTabRoleDescription(at(15) as? String)
        node.visibleSubset = useVisible && (at(12) as? [AXUIElement])?.count != children.count
        node.selected = at(16) as? Bool == true || (node.role == "tab" && (node.value as? NSNumber)?.intValue == 1)
        node.selectedChildren = (at(17) as? [AXUIElement] ?? []) + (at(18) as? [AXUIElement] ?? [])
        node.focusOrSelectionFailed = readFailed(7) || readFailed(16) || readFailed(17) || readFailed(18)
        // A missing subrole on an unreadable text field can hide AXSecureTextField.
        node.childrenFailed = childrenFailed || (axRole == "AXTextField" && readFailed(1))
        node.valueReadFailed = valueReadFailed
        return node
    }

    /// The parent element, if any.
    static func parent(_ element: AXUIElement) -> AXUIElement? {
        guard let parent = attribute(element, kAXParentAttribute), CFGetTypeID(parent as CFTypeRef) == AXUIElementGetTypeID() else { return nil }
        return (parent as! AXUIElement)
    }

    static func related(_ element: AXUIElement, _ attributeName: String) -> AXUIElement? {
        guard let value = attribute(element, attributeName), CFGetTypeID(value as CFTypeRef) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    /// Pure ownership predicate for `belongs(_:to:)`: distinguishes a sheet's children (whose `AXWindow`
    /// points at the parent document while `AXTopLevelUIElement` is the sheet itself) from sibling windows.
    static func belongsCheck(isSame: Bool, hasTop: Bool, topMatches: Bool, hasOwner: Bool, ownerMatches: Bool,
                             windowIsSheet: Bool, isInsideWindow: Bool) -> Bool {
        if isSame { return true }
        if hasTop {
            if !topMatches { return false }
            if hasOwner, ownerMatches { return true }
            return windowIsSheet || isInsideWindow
        }
        if hasOwner {
            if ownerMatches { return true }
            return windowIsSheet && isInsideWindow
        }
        return isInsideWindow
    }

    /// AXWindow on a sheet's child points at the *document*. AXTopLevelUIElement
    /// distinguishes the sheet. Never resolve a missing owner by role, label or PID alone.
    static func belongs(_ element: AXUIElement, to window: AXUIElement) -> Bool {
        if CFEqual(element, window) { return true }
        let top = related(element, kAXTopLevelUIElementAttribute)
        let owner = related(element, kAXWindowAttribute)
        let windowIsSheet = string(window, kAXRoleAttribute) == "AXSheet"
        if let top {
            if !CFEqual(top, window) { return false }
            if let owner, CFEqual(owner, window) { return true }
            return windowIsSheet || isInside(element, window)
        }
        if let owner {
            if CFEqual(owner, window) { return true }
            return windowIsSheet && isInside(element, window)
        }
        return isInside(element, window)
    }

    static func focusedWindow(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        setTimeout(app)
        return related(app, kAXFocusedWindowAttribute)
    }

    /// The app's focused element: the one control that has focus, whatever the others report.
    static func focusedElement(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        setTimeout(app)
        return related(app, kAXFocusedUIElementAttribute)
    }

    /// Context and pop-up menus the app has open now (never its menu bar). macOS puts an open context menu
    /// in a window layer of its own, outside every document window, so it is found from the app: an AXMenu
    /// among the app's children or alone in one of its windows, or the menu around whatever has focus.
    static func openMenus(pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        setTimeout(app)
        var out = [AXUIElement]()
        func add(_ menu: AXUIElement) {
            guard !out.contains(where: { CFEqual($0, menu) }) else { return }
            out.append(menu)
        }
        // A menu sits straight under the app, or (AppKit's context menus) alone in a window of its own.
        var windows = [AXUIElement]()
        for child in attribute(app, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            switch string(child, kAXRoleAttribute) {
            case "AXMenu": add(child)
            case "AXWindow": windows.append(child)
            default: break
            }
        }
        for window in attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] where !windows.contains(where: { CFEqual($0, window) }) {
            windows.append(window)
        }
        for window in windows.prefix(24) {
            for child in attribute(window, kAXChildrenAttribute) as? [AXUIElement] ?? [] where string(child, kAXRoleAttribute) == "AXMenu" {
                add(child)
            }
        }
        if var current = focusedElement(pid: pid) {
            for _ in 0..<12 {
                let role = string(current, kAXRoleAttribute)
                if role == "AXMenuBar" { break }
                if role == "AXMenu" { add(current); break }
                guard let up = parent(current) else { break }
                current = up
            }
        }
        // Only a menu that is actually showing: a closed menu keeps no frame on screen.
        return out.filter { menu in
            guard let size = size(attribute(menu, kAXSizeAttribute)) else { return false }
            return size.width >= 1 && size.height >= 1
        }
    }

    /// What is on screen at a point (global display points, top-left origin, as CGEvent uses), asked of the
    /// whole system, never one window: a context menu lives in its own pop-up layer above every window.
    /// `pid`: ask that app instead (its windows and pop-ups only).
    static func hit(at point: CGPoint, in pid: pid_t? = nil) -> AXUIElement? {
        let root = pid.map(AXUIElementCreateApplication) ?? AXUIElementCreateSystemWide()
        setTimeout(root)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        return hit
    }

    /// At most `limit` UTF-16 units (how the schema counts), never splitting a character.
    static func cap(_ text: String, _ limit: Int = 200) -> String {
        guard text.utf16.count > limit else { return text }
        var out = ""
        var used = 0
        for character in text {
            let width = character.utf16.count
            guard used + width <= limit else { break }
            out.append(character)
            used += width
        }
        return out
    }

    /// The text collapsed to single spaces and cut to `limit` characters (with an ellipsis), and whether it
    /// was cut, so an outline can say so.
    static func cut(_ text: String, _ limit: Int) -> (text: String, cut: Bool) {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return collapsed.count > limit ? (String(collapsed.prefix(limit - 1)) + "…", true) : (collapsed, false)
    }

    /// JSON string contents, without delimiters. Brackets in app text cannot introduce refs.
    static func escaped(_ text: String) -> String {
        // A leading combining mark can join the opening quote into a single Character.
        String(HandsCanonical.string(text).unicodeScalars.dropFirst().dropLast())
            .replacingOccurrences(of: "[", with: "\\u005b").replacingOccurrences(of: "]", with: "\\u005d")
    }

    /// Like `cut`, but line breaks kept as a literal \\n, so a multi-line value shows its lines in one outline
    /// line. Spaces are collapsed within each line only.
    static func cutLines(_ text: String, _ limit: Int) -> (text: String, cut: Bool) {
        // Preserve joiners, variation selectors and compatibility characters in displayed values.
        // Direction overrides still have no place in an outline read by an agent.
        let visible = String(text.unicodeScalars.filter { !HandsText.marks.contains($0.value) && $0.value != 0x200B && $0.value != 0xFEFF })
        let lines = visible.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let joined = lines.map { $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }.joined(separator: "\n")
        // Count a line break as two display characters, and escape only after cutting.
        if joined.utf8.count + lines.count - 1 <= limit { return (escaped(joined), false) }
        guard joined.count + lines.count - 1 > limit else { return (escaped(joined), false) }
        var remaining = limit - 1
        let prefix = joined.prefix { character in
            remaining -= character == "\n" ? 2 : 1
            return remaining >= 0
        }
        return (escaped(String(prefix)) + "…", true)
    }

    static func clean(_ text: String, _ limit: Int = 200) -> String {
        let collapsed = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return collapsed.count > limit ? String(collapsed.prefix(limit - 1)) + "…" : collapsed
    }

    /// Depth-first over the window, visible children first. `visit` returns false to skip a subtree.
    /// Returns true when the walk ran out of time or nodes (the result is partial). `strict`: an element that
    /// cannot be read (its subtree is skipped) or a subtree cut off by depth also makes it partial, for walks
    /// that must see everything (the password fields to black out).
    @discardableResult
    static func walk(_ root: AXUIElement, budget: TimeInterval = 0.25, maxNodes: Int = 4000, strict: Bool = false, includeOffscreen: Bool = false, searchRows: Bool = false,
                     prioritizing focus: AXUIElement? = nil,
                     visit: (HandsNode, _ depth: Int, _ parents: [HandsNode]) -> Bool) -> Bool {
        let result = walkDetailed(root, budget: budget, maxNodes: maxNodes, strict: strict, includeOffscreen: includeOffscreen,
                                  searchRows: searchRows, prioritizing: focus, visit: visit)
        return result.capped || result.unreadable
    }

    static func walkDetailed(_ root: AXUIElement, budget: TimeInterval = 0.25, maxNodes: Int = 4000, strict: Bool = false, includeOffscreen: Bool = false, searchRows: Bool = false,
                             prioritizing focus: AXUIElement? = nil,
                             visit: (HandsNode, _ depth: Int, _ parents: [HandsNode]) -> Bool) -> (capped: Bool, unreadable: Bool) {
        let deadline = Date().addingTimeInterval(budget)
        // Reorder only children already exposed by the window. An incomplete
        // parent chain leaves the normal traversal order intact.
        var path = [AXUIElement]()
        if let focus {
            var next: AXUIElement? = focus
            while let element = next, !CFEqual(element, root), path.count < 16, Date() < deadline {
                path.append(element)
                next = parent(element)
            }
            if let next, CFEqual(next, root) { path.reverse() } else { path.removeAll() }
        }
        var stack: [(AXUIElement, Int, [HandsNode])] = [(root, 0, [])]
        var count = 0
        var unreadable = false
        var capped = false
        while let (element, depth, parents) = stack.popLast() {
            if Date() > deadline || count >= maxNodes { return (true, unreadable) }
            count += 1
            guard var node = node(element, includeOffscreen: includeOffscreen) else { unreadable = unreadable || strict; continue }
            if !node.selected, let parent = parents.last {
                node.selected = parent.selectedChildren.contains { CFEqual($0, element) }
            }
            if strict, node.childrenFailed { unreadable = true }
            guard visit(node, depth, parents) else { continue }
            guard depth < 60 else { capped = capped || (strict && !node.children.isEmpty); continue }
            let chain = parents + [node]
            var children = node.children
            // A table can expose a visible subset through AXChildren and its full
            // set through AXRows. Only explicit searches may expand this scope.
            if searchRows, ["AXTable", "AXOutline"].contains(node.axRole),
               let rows = attribute(element, kAXRowsAttribute) as? [AXUIElement], !rows.isEmpty {
                var seen = Set(children.prefix(maxNodes).map { HandsRefs.AXElementKey(element: $0) })
                children += rows.prefix(maxNodes).filter { seen.insert(HandsRefs.AXElementKey(element: $0)).inserted }
                if rows.count > maxNodes { capped = true }
            }
            if depth < path.count, (depth == 0 || CFEqual(path[depth - 1], element)),
               let index = children.firstIndex(where: { CFEqual($0, path[depth]) }), index > 0 {
                let first = children.remove(at: index)
                children.insert(first, at: 0)
            }
            for child in children.reversed() { stack.append((child, depth + 1, chain)) }
        }
        return (capped, unreadable)
    }
}

/// Generation-stamped refs (`g4:e12`) for the Mac executor. Each element keeps one number for as long
/// as the app keeps it alive, with its fingerprint recorded per look generation. A ref resolves while its
/// element still has the identity it had in that look. When the app rebuilt the element (a list that
/// renumbered its rows, a toolbar that redrew), the same control is found again by that identity (role,
/// subrole, identifier and name) within the window, if exactly one control has it. Never a nearest-match
/// guess, and never an element that now says something else.
final class HandsRefs {
    private static let keep = 4
    private(set) var generation = 0
    private var numbers = [AXElementKey: Int]()
    private var elements = [Int: AXUIElement]()
    private var fingerprints = [Int: [Int: String]]()
    /// The identities looks let go of had recorded, for the last `archive` generations: a ref from one of them
    /// still names its control while it says what that look saw. Older than that, it is stale.
    private var archived = [Int: [Int: String]]()
    private static let archive = 64
    /// Each number's parent when a look last listed it: where a compact failure context looks around.
    private var lastParent = [Int: AXUIElement]()
    private var next = 1

    struct AXElementKey: Hashable {
        let element: AXUIElement
        static func == (a: Self, b: Self) -> Bool { CFEqual(a.element, b.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    @discardableResult
    func nextGeneration() -> Int {
        generation += 1
        fingerprints[generation] = [:]
        for old in fingerprints.keys where old <= generation - Self.keep {
            archived[old] = fingerprints[old]
            fingerprints[old] = nil
        }
        for old in archived.keys where old <= generation - Self.archive { archived[old] = nil }
        if elements.count > 20_000 {
            // A long session: forget elements the app has already destroyed, and what was kept about them.
            var forgotten = Set<Int>()
            for (number, element) in elements where HandsAX.isGone(element) {
                elements[number] = nil
                numbers[AXElementKey(element: element)] = nil
                lastParent[number] = nil
                forgotten.insert(number)
            }
            if !forgotten.isEmpty {
                for gen in archived.keys { archived[gen] = archived[gen]?.filter { !forgotten.contains($0.key) } }
            }
        }
        return generation
    }

    func register(_ node: HandsNode, parent: AXUIElement? = nil) -> String {
        let key = AXElementKey(element: node.element)
        let number: Int
        if let known = numbers[key] { number = known } else {
            number = next
            next += 1
            numbers[key] = number
            elements[number] = node.element
        }
        if generation == 0 { nextGeneration() }
        fingerprints[generation, default: [:]][number] = node.fingerprint
        if let parent { lastParent[number] = parent }
        return "g\(generation):e\(number)"
    }

    /// The element number in a ref, if it is one.
    static func number(_ ref: String) -> Int? {
        guard let match = ref.wholeMatch(of: #/g(\d+):(?:f\d+:)?e(\d+)/#) else { return nil }
        return Int(match.output.2)
    }

    /// Compare the issued handle even when its Accessibility attributes are unreadable.
    /// This does not resolve a target or authorize an action.
    func names(_ ref: String, _ element: AXUIElement) -> Bool {
        guard let (_, number) = issued(ref), let known = elements[number] else { return false }
        return CFEqual(known, element)
    }

    /// The element a ref named, as it reads now (whatever it says now), if the app still has it.
    func current(_ ref: String, read: (AXUIElement) -> HandsNode? = HandsAX.node) -> HandsNode? {
        guard let number = Self.number(ref), let element = elements[number] else { return nil }
        return read(element)
    }

    /// Where a ref's control was the last time a look listed it: its parent then.
    func parent(_ ref: String) -> AXUIElement? { Self.number(ref).flatMap { lastParent[$0] } }

    /// unknown_ref: no look ever gave that ref (a typo or a made-up number). stale_ref: a look gave it, and its
    /// control is gone or changed since.
    enum Failure: String, Error {
        case unknownRef = "unknown_ref", staleRef = "stale_ref", notFound = "not_found", ambiguous = "ambiguous_target"
    }

    /// Whether a look of this executor ever issued that ref. A look still kept knows exactly what it gave;
    /// one already let go can only be checked against the numbers handed out so far.
    private func issued(_ ref: String) -> (Int, Int)? {
        guard let match = ref.wholeMatch(of: #/g(\d+):e(\d+)/#), let gen = Int(match.output.1), let number = Int(match.output.2),
              gen >= 1, gen <= generation, number >= 1, number < next else { return nil }
        if let kept = fingerprints[gen], kept[number] == nil { return nil }
        return (gen, number)
    }

    /// A fingerprint that names one control: it has an identifier or a name, not only a role.
    static func identifiable(_ fingerprint: String) -> Bool {
        let parts = fingerprint.split(separator: "|", omittingEmptySubsequences: false)
        return parts.count >= 4 && (!parts[2].isEmpty || !parts[3...].joined(separator: "|").isEmpty)
    }

    /// `read` reads an element now (HandsAX.node). `relocate` lists the controls in the window with a
    /// fingerprint; without it a rebuilt element is stale.
    /// `rebound` hears the ref's current form when a ref from a look already let go still names the same,
    /// unchanged control (it is listed in the current look from then on).
    func resolve(_ ref: String, read: (AXUIElement) -> HandsNode? = HandsAX.node,
                 relocate: ((String) -> [HandsNode])? = nil, rebound: ((String) -> Void)? = nil) -> Result<HandsNode, Failure> {
        guard let (gen, number) = issued(ref) else { return .failure(.unknownRef) }
        // Its element was forgotten once the app destroyed it: stale.
        guard let element = elements[number] else { return .failure(.staleRef) }
        guard let seen = fingerprints[gen]?[number] else {
            // Its look was let go: the same element, alive and saying what that look saw it say, is still that
            // control. Anything else (renamed since, or a look too old to remember) is stale.
            // A newer look can repeat the identical control. Never overwrite
            // a conflicting identity or revive a control observed to have changed.
            guard fingerprints[gen] == nil, let then = archived[gen]?[number],
                  !fingerprints.values.contains(where: { $0[number].map { $0 != then } == true }),
                  !archived.contains(where: { $0.key > gen && $0.value[number].map { $0 != then } == true }),
                  let node = read(element), node.fingerprint == then else {
                return .failure(.staleRef)
            }
            fingerprints[generation, default: [:]][number] = then
            rebound?("g\(generation):e\(number)")
            return .success(node)
        }
        if let node = read(element), node.fingerprint == seen { return .success(node) }
        // Gone or changed: the same control again, by identity, if exactly one in the window has it.
        guard Self.identifiable(seen), let relocate else { return .failure(.staleRef) }
        let found = relocate(seen)
        guard found.count == 1, let node = found.first else { return .failure(.staleRef) }
        // Only the element moves: every look keeps the identity it recorded, so an old ref can never change
        // what a newer one names.
        elements[number] = node.element
        numbers[AXElementKey(element: node.element)] = number
        return .success(node)
    }
}

/// Mac windows Hands may drive, and the window a target names.
enum HandsWindows {
    /// Chrome itself: its windows belong to Foveo for Chrome while that is connected.
    static let chromeBrowsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary", "org.chromium.Chromium",
    ]

    /// Chromium browsers, whose tab strips name every open page.
    static let browsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev", "com.google.Chrome.canary",
        "org.chromium.Chromium", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser",
        "company.thebrowser.dia", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]

    struct Info {
        let id: CGWindowID
        let pid: pid_t
        let app: String
        let title: String
        let bounds: CGRect
        /// False for a window on another Space, or minimized: Foveo brings it forward before acting there.
        var onScreen = true
    }

    private final class ShareableIDBox: @unchecked Sendable {
        var ids: Set<CGWindowID>?
    }

    private static let shareableLock = NSLock()
    nonisolated(unsafe) private static var shareableCache: (at: Date, ids: Set<CGWindowID>)?

    /// Bounded synchronous snapshot of `SCShareableContent` non-desktop window IDs for pruning
    /// `.optionAll` ordered-out ghost windows when Screen Recording is granted.
    private static func shareableWindowIDs(timeout: TimeInterval = 0.35) -> Set<CGWindowID>? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        if let cached = shareableLock.withLock({ shareableCache }), Date().timeIntervalSince(cached.at) < 1.5 {
            return cached.ids
        }
        let box = ShareableIDBox()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            if let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) {
                box.ids = Set(content.windows.map(\.windowID))
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success, let ids = box.ids else { return nil }
        shareableLock.withLock { shareableCache = (Date(), ids) }
        return ids
    }

    /// Pure predicate deciding whether an off-screen `.optionAll` candidate window is a real
    /// minimized/off-Space window versus a stale closed/ordered-out `NSWindow` ghost.
    static func keepOffScreenWindow(
        title: String,
        memoryUsage: Int?,
        sharingState: Int?,
        axResponded: Bool,
        inAXWindows: Bool,
        windowMenuTitles: Set<String>?,
        inShareableContent: Bool?
    ) -> Bool {
        if let mem = memoryUsage, mem <= 0 { return false }
        if inAXWindows { return true }
        if sharingState == Int(CGWindowSharingType.none.rawValue) { return false }
        if let menuTitles = windowMenuTitles, !title.isEmpty, menuTitles.contains(HandsText.normalize(title)) {
            return true
        }
        if let inSC = inShareableContent { return inSC }
        // Only prune when AX positively answered for the app and neither AXWindows nor the Window menu listed it.
        return !axResponded
    }

    /// Normal app windows on every Space: the ones on screen first, front to back, then the rest. Leaves out
    /// tiny or invisible helper windows, stale closed `.optionAll` ghosts, and windows elsewhere that have no
    /// title or belong to a background app.
    static func list() -> [Info] {
        let onScreen = rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let all = rows(CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID))
        let trusted = AXIsProcessTrusted()
        var axCache = [pid_t: Set<CGWindowID>?]()
        var menuCache = [pid_t: Set<String>?]()
        var scLoaded = false
        var scIDs: Set<CGWindowID>?
        // Without Screen Recording, macOS withholds other apps' window titles: then a window elsewhere is
        // listed untitled rather than silently left out.
        // A hidden app's windows are not on another Space: they are hidden, and never offered.
        var list = merge(onScreen: onScreen, all: all, titled: CGPreflightScreenCaptureAccess(), regular: { pid in
            guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
            return app.activationPolicy == .regular && !app.isHidden
        }, verifyOffScreen: { info, row in
            let mem = row[kCGWindowMemoryUsage as String] as? Int
            let sharing = row[kCGWindowSharingState as String] as? Int
            if let mem, mem <= 0 { return false }
            guard trusted else {
                return sharing != Int(CGWindowSharingType.none.rawValue)
            }
            let axIDs: Set<CGWindowID>?
            if let cached = axCache[info.pid] {
                axIDs = cached
            } else {
                let liveAX: Set<CGWindowID>? = HandsMacExecutor.onOwner(info.pid) {
                    guard let windows = respondingWindows(info.pid) else { return nil }
                    return Set(windows.compactMap(HandsAX.windowID))
                }
                axCache[info.pid] = liveAX
                axIDs = liveAX
            }
            let inAX = axIDs?.contains(info.id) == true
            if inAX { return true }
            if sharing == Int(CGWindowSharingType.none.rawValue) { return false }
            var menuTitles: Set<String>?
            if axIDs != nil, !info.title.isEmpty {
                if let cached = menuCache[info.pid] {
                    menuTitles = cached
                } else {
                    let titles: Set<String>? = HandsMacExecutor.onOwner(info.pid) {
                        guard case .success(let items) = HandsApplicationMenu.choices(pid: info.pid, path: ["Window"]) else { return nil }
                        return Set(items.map { HandsText.normalize($0.name) })
                    }
                    menuCache[info.pid] = titles
                    menuTitles = titles
                }
                if let menuTitles, menuTitles.contains(HandsText.normalize(info.title)) {
                    return true
                }
            }
            var inSC: Bool?
            if axIDs != nil, CGPreflightScreenCaptureAccess() {
                if !scLoaded {
                    scIDs = shareableWindowIDs()
                    scLoaded = true
                }
                if let scIDs { inSC = scIDs.contains(info.id) }
            }
            return keepOffScreenWindow(
                title: info.title,
                memoryUsage: mem,
                sharingState: sharing,
                axResponded: axIDs != nil,
                inAXWindows: false,
                windowMenuTitles: menuTitles,
                inShareableContent: inSC
            )
        })
        if let modal = focusedModal(in: onScreen), !list.contains(where: { $0.id == modal.id }) {
            list.insert(modal, at: 0)
        }
        return list
    }

    /// An active app-owned modal or floating panel (such as Finder's Go to Folder box) may sit on a non-zero
    /// window layer (floating/modal level) while owning keyboard focus. Include it when the frontmost regular
    /// app exposes it as its focused AXWindow so agents can inspect, fill or dismiss it cleanly.
    static func focusedModal(in onScreen: [[String: Any]]) -> Info? {
        guard AXIsProcessTrusted(),
              let front = NSWorkspace.shared.frontmostApplication,
              front.activationPolicy == .regular, !front.isHidden else { return nil }
        let pid = front.processIdentifier
        guard let focused: (id: CGWindowID, title: String) = HandsMacExecutor.onOwner(pid, {
            guard let window = HandsAX.focusedWindow(pid: pid),
                  ["AXWindow", "AXSheet"].contains(HandsAX.string(window, kAXRoleAttribute) ?? ""),
                  let id = HandsAX.windowID(window) else { return nil }
            let title = HandsAX.string(window, kAXTitleAttribute) ?? ""
            return (id, title)
        }) else { return nil }
        if pid == getpid(), !HandsGuard.isOwnAllowed(focused.id) { return nil }
        return modalInfo(id: focused.id, pid: pid, fallbackTitle: focused.title, in: onScreen)
    }

    /// Pure lookup for a newly spawned child modal/alert window (e.g. a Save/Export "already exists.
    /// Do you want to replace it?" alert owned by the host app or XPC `openAndSavePanelService`).
    /// Service alerts require `panelFrame` overlap so an unrelated app's panel service window is never adopted.
    static func newAlertWindow(pid: pid_t, boundID: CGWindowID, beforeAppIDs: Set<CGWindowID>,
                               beforePanelServiceIDs: Set<CGWindowID>, rows: [[String: Any]],
                               panelFrame: CGRect? = nil,
                               bundleOf: (pid_t) -> String = bundleID) -> (id: CGWindowID, pid: pid_t)? {
        for entry in rows {
            guard let id = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init),
                  id != boundID,
                  let owner = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  let layer = entry[kCGWindowLayer as String] as? Int, (0...20).contains(layer),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.width > 40, bounds.height > 30 else { continue }
            let title = entry[kCGWindowName as String] as? String ?? ""
            guard !isHelper(title: title) else { continue }
            if owner == pid {
                if !beforeAppIDs.contains(id) { return (id, owner) }
            } else if isPanelService(bundle: bundleOf(owner)),
                      let hostFrame = panelFrame, !hostFrame.isEmpty,
                      hostFrame.insetBy(dx: -80, dy: -80).intersects(bounds) {
                if !beforePanelServiceIDs.contains(id) { return (id, owner) }
            }
        }
        return nil
    }

    /// Snapshot of on-screen layer 0..20 window IDs for `pid` and any XPC `openAndSavePanelService` process.
    static func alertWindowIDs(pid: pid_t, rows: [[String: Any]],
                               bundleOf: (pid_t) -> String = bundleID) -> (app: Set<CGWindowID>, panelService: Set<CGWindowID>) {
        var appIDs = Set<CGWindowID>()
        var serviceIDs = Set<CGWindowID>()
        for entry in rows {
            guard let id = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init),
                  let owner = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  let layer = entry[kCGWindowLayer as String] as? Int, (0...20).contains(layer),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            if owner == pid {
                appIDs.insert(id)
            } else if isPanelService(bundle: bundleOf(owner)) {
                serviceIDs.insert(id)
            }
        }
        return (appIDs, serviceIDs)
    }

    /// Pure row lookup for any on-screen modal/alert window by window ID (layer 0..20), used when explicitly
    /// binding a newly spawned alert or XPC panel dialog that is not listed at layer 0.
    static func modalInfo(id: CGWindowID, in rows: [[String: Any]]) -> Info? {
        guard let row = rows.first(where: {
            ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) == id
        }),
        let owner = (row[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) else { return nil }
        return modalInfo(id: id, pid: owner, in: rows)
    }

    /// Pure row lookup for an active app-owned modal/floating window (layer 0..20), testable without a screen.
    static func modalInfo(id: CGWindowID, pid: pid_t, fallbackTitle: String = "", in rows: [[String: Any]]) -> Info? {
        guard let row = rows.first(where: {
            ($0[kCGWindowNumber as String] as? Int).map(CGWindowID.init) == id &&
            ($0[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid
        }) else { return nil }
        guard let layer = row[kCGWindowLayer as String] as? Int, (0...20).contains(layer),
              (row[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
        let bounds = (row[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
        guard bounds.width > 40, bounds.height > 30 else { return nil }
        let cgTitle = row[kCGWindowName as String] as? String ?? ""
        let title = cgTitle.isEmpty ? fallbackTitle : cgTitle
        guard !isHelper(title: title) else { return nil }
        return Info(id: id, pid: pid, app: row[kCGWindowOwnerName as String] as? String ?? "", title: title, bounds: bounds, onScreen: true)
    }

    /// AppKit's own helper windows for open and save panels ("Save Panel Accessory View"): never a window
    /// anyone works in, on screen or off.
    static func isHelper(title: String) -> Bool {
        let lower = title.lowercased()
        return lower.hasSuffix("panel accessory view") || lower == "open and save panel service"
    }

    /// True when a window row belongs to macOS's verified remote Open/Save panel XPC view service.
    /// Cross-process exemptions must verify the bundle identity, never window title or app name alone.
    static func isPanelService(bundle: String) -> Bool {
        bundle.lowercased() == "com.apple.appkit.xpc.openandsavepanelservice"
    }

    /// On-screen remote Open/Save panel service layers hosted inside `windowFrame` (e.g. macOS's
    /// XPC `openAndSavePanelService` embedded inside an NSOpenPanel or NSSavePanel).
    static func panelServiceCompanions(of windowFrame: CGRect?, rows: [[String: Any]],
                                       bundleOf: (pid_t) -> String = bundleID) -> Set<CGWindowID> {
        guard let frame = windowFrame, !frame.isEmpty else { return [] }
        let container = frame.insetBy(dx: -16, dy: -16)
        var out = Set<CGWindowID>()
        for entry in rows {
            guard let id = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init),
                  let owner = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  container.contains(bounds) else { continue }
            if isPanelService(bundle: bundleOf(owner)) {
                out.insert(id)
            }
        }
        return out
    }

    /// True when `windowFrame` hosts an XPC Open/Save panel service layer, or (for a non-standard popover/sheet
    /// such as macOS Tahoe's standalone Go to Folder window) sits directly inside one.
    static func hasPanelServiceOverlap(for windowFrame: CGRect?, isStandardWindow: Bool, rows: [[String: Any]],
                                       bundleOf: (pid_t) -> String = bundleID) -> Bool {
        if !panelServiceCompanions(of: windowFrame, rows: rows, bundleOf: bundleOf).isEmpty {
            return true
        }
        guard !isStandardWindow, let frame = windowFrame, !frame.isEmpty else { return false }
        for entry in rows {
            guard let owner = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.insetBy(dx: -16, dy: -16).contains(frame) else { continue }
            if isPanelService(bundle: bundleOf(owner)) {
                return true
            }
        }
        return false
    }

    /// The window list as plain rows, so the merge below can be tested without a screen.
    static func rows(_ raw: CFArray?) -> [[String: Any]] { (raw as? [[String: Any]]) ?? [] }

    static func merge(onScreen: [[String: Any]], all: [[String: Any]], titled: Bool = true, regular: (pid_t) -> Bool,
                      verifyOffScreen: ((Info, [String: Any]) -> Bool)? = nil) -> [Info] {
        var seen = Set<CGWindowID>()
        var out = [Info]()
        for row in onScreen {
            guard let info = info(row), !isHelper(title: info.title), seen.insert(info.id).inserted else { continue }
            out.append(info)
        }
        for row in all {
            guard var info = info(row), !seen.contains(info.id) else { continue }
            // Elsewhere: only titled windows of apps that show in the Dock, never their hidden helpers (when
            // titles can be read at all). Also reject zero-memory ordered-out ghosts.
            if let mem = row[kCGWindowMemoryUsage as String] as? Int, mem <= 0 { continue }
            guard !info.title.isEmpty || !titled, !info.app.isEmpty, !isHelper(title: info.title), regular(info.pid) else { continue }
            if let verifyOffScreen, !verifyOffScreen(info, row) { continue }
            seen.insert(info.id)
            info.onScreen = false
            out.append(info)
        }
        return out
    }

    private static func info(_ entry: [String: Any]) -> Info? {
        guard entry[kCGWindowLayer as String] as? Int == 0,
              let id = entry[kCGWindowNumber as String] as? Int,
              let pid = entry[kCGWindowOwnerPID as String] as? Int,
              (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return nil }
        let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .zero
        guard bounds.width > 40, bounds.height > 30 else { return nil }
        return Info(id: CGWindowID(id), pid: pid_t(pid), app: entry[kCGWindowOwnerName as String] as? String ?? "",
                    title: entry[kCGWindowName as String] as? String ?? "", bounds: bounds)
    }

    static func bundleID(_ pid: pid_t) -> String { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "" }

    // MARK: Documents, palettes and helpers

    /// What a window is to an agent. A palette is an app's floating toolbar or inspector (Freeform's pen
    /// tools); a phantom is a helper window the app does not show to Accessibility at all.
    /// A sheet is attached to a document window and shown in that window's look, never offered on its own.
    enum Kind: String { case document, palette, phantom, sheet }

    static let documentSubroles: Set<String> = ["AXStandardWindow", "AXDialog", "AXSystemDialog"]
    static let paletteSubroles: Set<String> = ["AXFloatingWindow", "AXSystemFloatingWindow"]

    /// `subrole`: nil when Accessibility was not asked (nothing to tell apart), .some(nil) when the app's
    /// Accessibility windows do not include it.
    static func kind(_ info: Info, subrole: String??) -> Kind {
        guard info.onScreen, let asked = subrole else { return .document }
        guard let found = asked else { return info.title.isEmpty ? .phantom : .document }
        if documentSubroles.contains(found) { return .document }
        if paletteSubroles.contains(found) { return .palette }
        return info.title.isEmpty ? .phantom : .document
    }

    /// The windows to offer: an app's palettes and phantom helpers are left out whenever the same app has a
    /// document window to offer instead, so no app is ever left with none.
    static func documents(_ windows: [Info], kinds: [CGWindowID: Kind]) -> [Info] {
        let apps = Set(windows.filter { (kinds[$0.id] ?? .document) == .document }.map(\.pid))
        return windows.filter { (kinds[$0.id] ?? .document) == .document || (kinds[$0.id] != .sheet && !apps.contains($0.pid)) }
    }

    private static let kindLock = NSLock()
    nonisolated(unsafe) private static var kindCache: (key: String, at: Date, kinds: [CGWindowID: Kind])?

    /// Kinds for the windows on screen, asking Accessibility only about apps with two or more windows there,
    /// or an untitled one (a single titled window is a document). Cached for a moment: status calls it often.
    static func kinds(_ windows: [Info], trusted: Bool = AXIsProcessTrusted()) -> [CGWindowID: Kind] {
        guard trusted else { return [:] }
        let shown = windows.filter(\.onScreen)
        let byApp = Dictionary(grouping: shown, by: \.pid)
        let asked = byApp.filter { $0.value.count > 1 || $0.value.contains { $0.title.isEmpty } }
        let key = asked.keys.sorted().map { pid in "\(pid):" + asked[pid]!.map { "\($0.id)" }.joined(separator: ",") }.joined(separator: ";")
        if let cached = kindLock.withLock({ kindCache }), cached.key == key, Date().timeIntervalSince(cached.at) < 2 { return cached.kinds }
        var out = [CGWindowID: Kind]()
        for (pid, infos) in asked {
            let (subroles, sheets, focusedID) = HandsMacExecutor.onOwner(pid) {
                (self.subroles(pid), self.sheets(pid), HandsAX.focusedWindow(pid: pid).flatMap(HandsAX.windowID))
            }
            let isFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            for info in infos {
                if sheets[info.id] != nil {
                    out[info.id] = .sheet
                } else if isFront, focusedID == info.id {
                    // Never drop the frontmost app's currently focused AXWindow (e.g. Finder's Go to Folder).
                    out[info.id] = .document
                } else {
                    out[info.id] = kind(info, subrole: .some(subroles[info.id]))
                }
            }
        }
        kindLock.withLock { kindCache = (key, Date(), out) }
        return out
    }

    /// Each of the app's Accessibility windows, by window number: its subrole.
    static func subroles(_ pid: pid_t) -> [CGWindowID: String] {
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app)
        var out = [CGWindowID: String]()
        for window in HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
            if let id = HandsAX.windowID(window) { out[id] = HandsAX.string(window, kAXSubroleAttribute) ?? "" }
        }
        return out
    }

    /// The window numbers of the sheets attached to this window. macOS gives each sheet a window of its own,
    /// but Accessibility often reports the parent's number for it: then the sheet's window is the one of the
    /// app's on-screen windows that Accessibility does not list and that lies where the sheet is.
    static func sheetIDs(of window: AXUIElement, pid: pid_t, rows: [[String: Any]]? = nil, listed: Set<CGWindowID>? = nil) -> Set<CGWindowID> {
        let sheets = sheetElements(of: window)
        guard !sheets.isEmpty else { return [] }
        let own = HandsAX.windowID(window)
        let rows = rows ?? self.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        let listed = listed ?? Set(subroles(pid).keys)
        var out = Set<CGWindowID>()
        for sheet in sheets {
            if let id = HandsAX.windowID(sheet), id != own {
                out.insert(id)
                continue
            }
            guard let origin = HandsAX.point(HandsAX.attribute(sheet, kAXPositionAttribute)),
                  let size = HandsAX.size(HandsAX.attribute(sheet, kAXSizeAttribute)),
                  let id = sheetWindow(at: CGRect(origin: origin, size: size), pid: pid, rows: rows, listed: listed.union(own.map { [$0] } ?? []))
            else { continue }
            out.insert(id)
        }
        return out
    }

    /// The sheets open on a window: its AXSheets, and any child whose role is AXSheet (apps and macOS
    /// versions differ in which they offer).
    static func sheetElements(of window: AXUIElement) -> [AXUIElement] {
        var out = HandsAX.attribute(window, "AXSheets") as? [AXUIElement] ?? []
        for child in HandsAX.attribute(window, kAXChildrenAttribute) as? [AXUIElement] ?? []
        where HandsAX.string(child, kAXRoleAttribute) == "AXSheet" && !out.contains(where: { CFEqual($0, child) }) {
            out.append(child)
        }
        return out
    }

    /// The app's on-screen window that shows a sheet with this frame (global points, top-left origin): the
    /// one Accessibility does not list whose bounds match the frame, or failing that hold its middle.
    static func sheetWindow(at frame: CGRect, pid: pid_t, rows: [[String: Any]], listed: Set<CGWindowID>) -> CGWindowID? {
        let candidates: [(CGWindowID, CGRect)] = rows.compactMap { entry in
            guard let id = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init), !listed.contains(id),
                  (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == pid, entry[kCGWindowLayer as String] as? Int ?? 0 == 0,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) })
            else { return nil }
            return (id, bounds)
        }
        let close = { (a: CGFloat, b: CGFloat) in abs(a - b) <= 4 }
        if let exact = candidates.first(where: { close($0.1.minX, frame.minX) && close($0.1.minY, frame.minY)
            && close($0.1.width, frame.width) && close($0.1.height, frame.height) }) { return exact.0 }
        return candidates.filter { $0.1.contains(CGPoint(x: frame.midX, y: frame.midY)) }
            .min { $0.1.width * $0.1.height < $1.1.width * $1.1.height }?.0
    }

    /// Each sheet of the app's windows, by its window number: the window it is attached to.
    static func sheets(_ pid: pid_t) -> [CGWindowID: CGWindowID] {
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app)
        let windows = HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        let listed = Set(windows.compactMap(HandsAX.windowID))
        let rows = self.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        var out = [CGWindowID: CGWindowID]()
        for window in windows {
            guard let id = HandsAX.windowID(window) else { continue }
            for sheet in sheetIDs(of: window, pid: pid, rows: rows, listed: listed) { out[sheet] = id }
        }
        return out
    }

    /// The app's other on-screen windows that belong with this one rather than cover it.
    /// Delegates to `ownedCompanions(of:pid:rows:subroles:boundIsMain:sheetIDs:allowOwn:)`:
    /// sibling `AXStandardWindow`s are never included, while same-PID palettes, sheets, and
    /// (when `boundIsMain` is true) intersecting popovers/inline panels are included.
    static func companions(
        of window: CGWindowID,
        pid: pid_t,
        rows: [[String: Any]],
        subroles: [CGWindowID: String],
        boundIsMain: Bool = false,
        sheetIDs: Set<CGWindowID> = [],
        allowOwn: (CGWindowID) -> Bool = { _ in true }
    ) -> Set<CGWindowID> {
        ownedCompanions(
            of: window,
            pid: pid,
            rows: rows,
            subroles: subroles,
            boundIsMain: boundIsMain,
            sheetIDs: sheetIDs,
            allowOwn: allowOwn
        )
    }

    /// What is in front of a point Foveo is about to press.
    enum Cover: Equatable {
        /// The bound window, or one of its own palettes, shows there.
        case clear
        /// Another window covers it.
        case covered(Blocker)
        /// The login window or a security prompt is there.
        case security
        /// The bound window is not there at all (moved, closed, or another Space).
        case missing
    }

    struct Blocker: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let app: String
        let title: String
        let bounds: CGRect

        /// Location summary for reuse in both ordinary and security-alert occlusion descriptions.
        func describeLocation(over frame: CGRect) -> String {
            let screen = "at x \(Int(bounds.minX)), y \(Int(bounds.minY)), \(Int(bounds.width))×\(Int(bounds.height)) points on screen"
            let overlap = bounds.intersection(frame)
            guard !overlap.isNull, frame.width > 0, frame.height > 0 else { return screen }
            let f = { (v: CGFloat) in String(format: "%.2f", Double(v)) }
            let part = "x \(f((overlap.minX - frame.minX) / frame.width))–\(f((overlap.maxX - frame.minX) / frame.width)), " +
                "y \(f((overlap.minY - frame.minY) / frame.height))–\(f((overlap.maxY - frame.minY) / frame.height))"
            return "\(screen); over \(part) of the window in normalized space"
        }

        /// Which window, and where, so the agent can tell the person what to move.
        /// When the blocker belongs to the same process as the bound window (`boundPID == pid`),
        /// reports it explicitly instead of a generic occlusion message.
        func describe(over frame: CGRect, boundPID: pid_t? = nil) -> String {
            if let boundPID, pid == boundPID {
                let cleanApp = app.isEmpty ? "this app" : app
                if title.isEmpty {
                    return "Own popover of \(cleanApp) covers that point (\(describeLocation(over: frame)))."
                }
                return "Another window of \(cleanApp) \"\(HandsAX.clean(title, 60))\" covers that point (\(describeLocation(over: frame)))."
            }
            let name = title.isEmpty ? app : "\(app) \"\(HandsAX.clean(title, 60))\""
            return "\(name) covers that point (\(describeLocation(over: frame)))."
        }
    }

    /// Identifies the specific system security / alert window covering `point` (e.g. `UserNotificationCenter`
    /// or `SecurityAgent`) so callers can report an actionable occlusion message instead of an opaque stop.
    static func securityBlocker(at point: CGPoint, in rows: [[String: Any]], me: pid_t, window: CGWindowID,
                                security: (pid_t) -> Bool) -> Blocker? {
        for entry in rows {
            guard let id = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init),
                  let owner = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.contains(point) else { continue }
            if id == window { return nil }
            if owner == me, !HandsGuard.isOwnAllowed(id) { continue }
            if security(owner) {
                return Blocker(id: id, pid: owner, app: entry[kCGWindowOwnerName as String] as? String ?? "",
                               title: entry[kCGWindowName as String] as? String ?? "", bounds: bounds)
            }
        }
        return nil
    }

    /// Actionable message naming the occluding macOS system alert (such as `UserNotificationCenter`) and where it sits.
    static func describeSecurityBlocker(_ blocker: Blocker?, over frame: CGRect) -> String {
        guard let blocker else {
            return "Blocked by a macOS system alert covering the target. Dismiss or move the alert before retrying."
        }
        let appName = blocker.app.isEmpty ? "system alert" : blocker.app
        let name = blocker.title.isEmpty ? appName : "\(appName) \"\(HandsAX.clean(blocker.title, 60))\""
        return "Blocked by a macOS system alert (\(name)) covering the target (\(blocker.describeLocation(over: frame))). Dismiss or move the system alert before retrying."
    }

    /// Front to back. Foveo's own pill and brackets never count; neither do the app's own palettes, nor
    /// windows above the normal layer (menus, the Dock) of other apps, as before.
    static func cover(at point: CGPoint, in rows: [[String: Any]], me: pid_t, window: CGWindowID, pid: pid_t,
                      companions: Set<CGWindowID>, panelHelpers: Set<CGWindowID> = [], security: (pid_t) -> Bool) -> Cover {
        for entry in rows {
            guard let id = (entry[kCGWindowNumber as String] as? Int).map(CGWindowID.init),
                  let owner = (entry[kCGWindowOwnerPID as String] as? Int).map(pid_t.init),
                  (entry[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = (entry[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.contains(point) else { continue }
            if id == window { return .clear }
            if owner == me, !HandsGuard.isOwnAllowed(id) { continue }
            if security(owner) { return .security }
            if panelHelpers.contains(id) { continue }
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            if owner == pid, layer != 0 || companions.contains(id) { continue }
            if layer != 0 { continue }
            return .covered(Blocker(id: id, pid: owner, app: entry[kCGWindowOwnerName as String] as? String ?? "",
                                    title: entry[kCGWindowName as String] as? String ?? "", bounds: bounds))
        }
        return .missing
    }

    /// Independent of the app's AX service. A failed WindowServer read is unknown,
    /// never evidence of closure. Window numbers alone can be reused by another app.
    static func presence(_ id: CGWindowID, pid: pid_t) -> Bool? {
        guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]] else { return nil }
        return info.contains {
            $0[kCGWindowNumber as String] as? CGWindowID == id && $0[kCGWindowOwnerPID as String] as? pid_t == pid
        }
    }

    static func respondingWindows(_ pid: pid_t) -> [AXUIElement]? {
        let app = AXUIElementCreateApplication(pid)
        HandsAX.setTimeout(app)
        return HandsAX.attribute(app, kAXWindowsAttribute) as? [AXUIElement]
    }

    static func element(for id: CGWindowID, pid: pid_t) -> AXUIElement? {
        if let windows = respondingWindows(pid),
           let first = windows.first(where: { HandsAX.windowID($0) == id }) {
            // Safari includes address suggestion images in AXWindows with
            // the document's number. An image is never a window to raise.
            if bundleID(pid) == "com.apple.Safari", HandsAX.string(first, kAXRoleAttribute) == "AXImage" {
                let documents = windows.filter {
                    HandsAX.windowID($0) == id && HandsAX.string($0, kAXRoleAttribute) == "AXWindow"
                        && HandsAX.string($0, kAXSubroleAttribute) == "AXStandardWindow" && HandsAX.pid($0) == pid
                }
                return documents.count == 1 ? documents.first : nil
            }
            return first
        }
        // An active modal/floating panel or attached sheet (such as Finder's Go to Folder)
        // can be exposed as AXFocusedWindow or in a parent window's AXSheets without appearing in AXWindows.
        if let focused = HandsAX.focusedWindow(pid: pid),
           ["AXWindow", "AXSheet"].contains(HandsAX.string(focused, kAXRoleAttribute) ?? ""),
           HandsAX.windowID(focused) == id, HandsAX.pid(focused) == pid {
            return focused
        }
        if let windows = respondingWindows(pid) {
            for parent in windows {
                for sheet in sheetElements(of: parent) {
                    if HandsAX.windowID(sheet) == id, HandsAX.pid(sheet) == pid {
                        return sheet
                    }
                }
            }
        }
        return nil
    }

    /// Whether an active window of the same app is an attached sheet or child modal/floating panel
    /// belonging to the bound document window, rather than a separate sibling document.
    static func isAttachedChild(role: String, subrole: String, modal: Bool, isSheetOfParent: Bool, parentIsMain: Bool) -> Bool {
        if isSheetOfParent { return true }
        guard parentIsMain else { return false }
        return role == "AXSheet" || modal || ["AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow"].contains(subrole)
    }
}
