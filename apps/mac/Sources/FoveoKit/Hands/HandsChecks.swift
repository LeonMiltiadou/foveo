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
        let current = HandsAX.focusedElement(pid: pid).flatMap { HandsAX.belongs($0, to: window) ? $0 : nil }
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
            // A browser toolbar has no relationship to submit buttons inside the page.
            // Still inspect the focused control and the native default button.
            if HandsMacExecutor.browserToolbar(node, bundle: bundle) { context.focusRole = "searchbox" }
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
    var selection: String?
    var title: String? = ""
    var sheets: Int? = 0
    var windows: Int? = 0
    /// The window's static text (a calculator's display, a status line), so a key that changes only what
    /// is shown still reads as a change.
    var texts: String? = ""
    /// How long the focused element's text is, in UTF-16 units: nil when it could not be read.
    var valueCount: Int? = 0
    /// The focused element's role, so text lost from a text field can be told from a list that changed.
    var focusRole: String? = ""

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
            if HandsAX.belongs(focused as! AXUIElement, to: window), let node = HandsAX.node(focused as! AXUIElement) {
                out.focus = node.fingerprint + "#\(CFHash(node.element))"
                // Long documents are compared by length and both ends, never kept whole.
                // An absent or unreadable value is not evidence of an empty document.
                out.value = node.valueText.map { "\($0.count):\($0.prefix(200)):\($0.suffix(200))" }
                // UTF-16 units, as a selection's range counts them.
                out.valueCount = node.valueText.map(\.utf16.count)
                out.focusRole = node.role
            } else {
                out.focus = nil
                out.value = nil
                out.valueCount = nil
                out.focusRole = nil
            }
        case .failed: (out.focus, out.value, out.valueCount, out.focusRole) = (nil, nil, nil, nil)
        default: break
        }
        switch read(window, kAXTitleAttribute) {
        case .value(let title): out.title = title as? String ?? ""
        case .none: out.title = ""
        case .failed: out.title = nil
        }
        switch read(window, "AXSheets") {
        case .value(let sheets):
            var list = sheets as? [AXUIElement] ?? []
            switch read(window, kAXChildrenAttribute) {
            case .value(let children):
                if let kids = children as? [AXUIElement] {
                    var childReadFailed = false
                    for child in kids {
                        let role = HandsAX.readString(child, kAXRoleAttribute)
                        if !role.ok { childReadFailed = true; break }
                        if role.value == "AXSheet", !list.contains(where: { CFEqual($0, child) }) {
                            list.append(child)
                        }
                    }
                    out.sheets = childReadFailed ? nil : list.count
                } else {
                    out.sheets = list.count
                }
            case .none:
                out.sheets = list.count
            case .failed:
                out.sheets = nil
            }
        case .none:
            switch read(window, kAXChildrenAttribute) {
            case .value(let children):
                if let kids = children as? [AXUIElement] {
                    var count = 0
                    var childReadFailed = false
                    for child in kids {
                        let role = HandsAX.readString(child, kAXRoleAttribute)
                        if !role.ok { childReadFailed = true; break }
                        if role.value == "AXSheet" { count += 1 }
                    }
                    out.sheets = childReadFailed ? nil : count
                } else {
                    out.sheets = 0
                }
            case .none:
                out.sheets = 0
            case .failed:
                out.sheets = nil
            }
        case .failed: out.sheets = nil
        }
        switch read(app, kAXWindowsAttribute) {
        case .value(let windows):
            let list = windows as? [AXUIElement] ?? []
            if pid == getpid() {
                let overlays = HandsHUD.activeOverlayWindowIDs()
                out.windows = list.filter { win in
                    guard let id = HandsAX.windowID(win) else { return true }
                    return !overlays.contains(id)
                }.count
            } else {
                out.windows = list.count
            }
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
        evidence(before: before, after: after) == nil ? "sent" : "confirmed"
    }

    /// What changed between two reads, as the evidence a confirmed step carries, or nil when nothing read
    /// both times changed. A failed read is never a change.
    static func evidence(before: HandsObserved?, after: HandsObserved?, includeFocus: Bool = true) -> String? {
        guard let before, let after else { return nil }
        func changed<T: Equatable>(_ a: T?, _ b: T?) -> Bool { a != nil && b != nil && a != b }
        if let a = before.windows, let b = after.windows, a != b { return b > a ? "window_opened" : "element_gone" }
        if let a = before.sheets, let b = after.sheets, a != b { return b > a ? "sheet_opened" : "element_gone" }
        if changed(before.title, after.title) { return "title_changed" }
        // Browser buttons can take focus on mouse down, even when a redraw
        // prevents the click. Keep looking for an independent change.
        if includeFocus, changed(before.focus, after.focus) { return "focus_changed" }
        if let focus = before.focus, focus == after.focus {
            if changed(before.value, after.value) { return "value_changed" }
            if changed(before.selection, after.selection) { return "selection_changed" }
        }
        // Status lines (including line and column numbers) are not document contents.
        if changed(before.texts, after.texts) { return "display_changed" }
        return nil
    }

    /// Choosing a menu item dismisses it and can move focus back to the
    /// document. Neither the item's selection nor its disappearance proves
    /// that the command ran. Require a separate change in the document.
    static func menuEvidence(before: HandsObserved, after: HandsObserved) -> String? {
        let change = evidence(before: before, after: after, includeFocus: false)
        return change == "element_gone" ? nil : change
    }

    /// Evidence observed on the invoked application menu item itself when the parent menu remains live
    /// (for example "Make Plain Text" flipping to "Make Rich Text", "Save" becoming disabled, or a
    /// checkmark toggling). Unreadable AX states never confirm.
    static func menuItemEvidence(markBefore: String?, markAfter: String?, itemStatus: String, parentValid: Bool) -> String? {
        guard parentValid else { return nil }
        if itemStatus == "not_found" || itemStatus == "disabled" { return "receiver_changed" }
        if itemStatus == "ok", let markBefore, let markAfter, markAfter != markBefore { return "checked_changed" }
        return nil
    }

    /// Evidence that an application menu command (such as File > Export… or File > Save…) opened
    /// a sheet, modal dialog, or alert window. Unchanged counts and non-modal focus shifts stay nil.
    static func menuSheetEvidence(sheetCountBefore: Int, sheetCountAfter: Int, hasNewSheetElement: Bool,
                                  modalCountBefore: Int, modalCountAfter: Int,
                                  focusedChangedToDialogOrSheet: Bool, newAlertWindowDetected: Bool) -> String? {
        if hasNewSheetElement || sheetCountAfter > sheetCountBefore { return "sheet_opened" }
        if modalCountAfter > modalCountBefore { return "sheet_opened" }
        if focusedChangedToDialogOrSheet || newAlertWindowDetected { return "sheet_opened" }
        return nil
    }

    /// Evidence for pressing a Save/Export or Cancel button on an attached Save/Export sheet or panel.
    /// A nested Replace alert confirms as `sheet_opened`; a verified dismissal confirms as `window_closed`;
    /// a genuine no-op where the sheet stays open returns nil (unconfirmed).
    static func saveButtonEvidence(isSaveButton: Bool, openedNestedAlert: Bool, sheetDismissed: Bool) -> String? {
        if isSaveButton && openedNestedAlert { return "sheet_opened" }
        if sheetDismissed { return "window_closed" }
        return nil
    }

    /// Rich confirmation outcome for pressing Save or Cancel on a Save sheet:
    /// - Nested alert -> `("sheet_opened", nil)`
    /// - Save + sheet dismissed + dirty cleared / `AXDocument` changed -> `("document_saved", nil)`
    /// - Save + sheet dismissed + window title changed -> `("title_changed", nil)`
    /// - Save + sheet dismissed cleanly without error alert -> `("sheet_closed", "sheet_dismissed")`
    /// - Cancel + sheet dismissed -> `("window_closed", nil)`
    static func saveSheetPressOutcome(
        isSaveButton: Bool,
        openedNestedAlert: Bool,
        sheetDismissed: Bool,
        saveBefore: DocumentSaveState?,
        saveAfter: DocumentSaveState?,
        docBefore: String,
        docAfter: String
    ) -> (evidence: String, verification: String?)? {
        if isSaveButton && openedNestedAlert { return ("sheet_opened", nil) }
        guard sheetDismissed else { return nil }
        if !isSaveButton { return ("window_closed", nil) }
        if let saveBefore, let saveAfter, DocumentSaveState.confirmedSave(before: saveBefore, after: saveAfter) != nil {
            return ("document_saved", nil)
        }
        if !docAfter.isEmpty && docAfter != docBefore {
            return ("document_saved", nil)
        }
        if let beforeTitle = saveBefore?.title, let afterTitle = saveAfter?.title,
           !afterTitle.isEmpty, beforeTitle != afterTitle {
            return ("title_changed", nil)
        }
        return ("sheet_closed", "sheet_dismissed")
    }

    /// Confirms browser or document `press` when the document address (`AXURL`) or window/page
    /// title changed after dispatch. Requires both before and after reads to succeed and be non-empty
    /// so a recovered attribute read is never mistaken for a change.
    static func navigationOrTitleEvidence(
        titleBefore: String?,
        titleAfter: String?,
        addressBefore: String?,
        addressAfter: String?,
        webURLBefore: String? = nil,
        webURLAfter: String? = nil,
        webTitleBefore: String? = nil,
        webTitleAfter: String? = nil
    ) -> String? {
        if let before = addressBefore, let after = addressAfter, !before.isEmpty, !after.isEmpty, after != before {
            return "navigation_changed"
        }
        if let before = webURLBefore, let after = webURLAfter, !before.isEmpty, !after.isEmpty, after != before {
            return "navigation_changed"
        }
        if let before = titleBefore, let after = titleAfter, !before.isEmpty, !after.isEmpty, after != before {
            return "title_changed"
        }
        if let before = webTitleBefore, let after = webTitleAfter, !before.isEmpty, !after.isEmpty, after != before {
            return "title_changed"
        }
        return nil
    }

    /// True when a pointer step targets a graphical/canvas/3D surface that qualifies for
    /// targeted masked luma pixel-diff confirmation when AX attributes do not change.
    static func usesTargetedPixelDiff(
        verb: String,
        axRole: String?,
        role: String?,
        readable: Bool,
        inMenu: Bool,
        bundle: String
    ) -> Bool {
        if verb == "stroke" { return true }
        if inMenu { return false }
        if verb == "click_at" {
            return isNonAXCanvas(axRole: axRole, role: role, readable: readable, inMenu: inMenu)
        }
        if verb == "drag" {
            if axRole == "AXSlider" || role == "slider" { return false }
            if bundle == "com.apple.Chess" { return true }
            if isNonAXCanvas(axRole: axRole, role: role, readable: readable, inMenu: inMenu) { return true }
            return ["AXGroup", "AXImage", "AXUnknown", "AXLayoutArea"].contains(axRole ?? "")
        }
        return false
    }

    /// Snapshot of interactive controls and toolbars in a window, used to confirm menu commands
    /// that reveal in-window UI (such as Edit > Find > Find and Replace… or View > Show Markup Toolbar).
    /// Returns `nil` when the walk is capped or unreadable so partial reads never falsely confirm.
    struct WindowControls: Equatable {
        let items: [String: Int]

        static func read(window: AXUIElement) -> WindowControls? {
            var counts = [String: Int]()
            let partial = HandsAX.walk(window, budget: 0.12, maxNodes: 600, strict: true) { node, _, _ in
                if node.axRole == "AXToolbar" || HandsAX.interactive.contains(node.role) {
                    let key = node.secure ? "\(node.axRole)|\(node.subrole)|secure" : node.fingerprint
                    counts[key, default: 0] += 1
                }
                return !["AXWebArea", "AXTable", "AXOutline", "AXBrowser"].contains(node.axRole)
            }
            return partial ? nil : WindowControls(items: counts)
        }

        static func confirmedAppearance(before: WindowControls?, after: WindowControls?) -> String? {
            guard let before, let after else { return nil }
            for (key, count) in after.items where count > (before.items[key] ?? 0) {
                return "display_changed"
            }
            return nil
        }
    }

    /// Observable dirty/edited document state around a Save (`Meta+s`) command.
    /// Reads Accessibility metadata ONLY (never filesystem stat/xattr on user document paths, which
    /// can block on macOS Folder TCC inside `~/Documents`, `~/Desktop`, or `~/Downloads`).
    /// Nil fields indicate an unreadable attribute and are never treated as a cleared dirty state.
    struct DocumentSaveState: Equatable {
        var edited: Bool?
        var title: String?
        var editedBadge: Bool?
        var document: String?
        var documentReadOK: Bool = true

        static func read(window: AXUIElement) -> DocumentSaveState {
            var state = DocumentSaveState()
            if let edited = HandsAX.attribute(window, "AXEdited") as? Bool {
                state.edited = edited
            }
            let titleRead = HandsAX.readString(window, kAXTitleAttribute)
            state.title = titleRead.value
            var sawBadge = false
            var badgeReadFailed = !titleRead.ok
            if let title = titleRead.value,
               title.range(of: #"(?:—|-|\s)Edited\s*$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                sawBadge = true
            }
            var rawChildren: CFTypeRef?
            let childrenErr = AXUIElementCopyAttributeValue(window, kAXChildrenAttribute as CFString, &rawChildren)
            if childrenErr == .success, let children = rawChildren as? [AXUIElement] {
                for child in children {
                    let roleRead = HandsAX.readString(child, kAXRoleAttribute)
                    let subroleRead = HandsAX.readString(child, kAXSubroleAttribute)
                    if !roleRead.ok { badgeReadFailed = true; continue }
                    let role = roleRead.value ?? ""
                    let subrole = subroleRead.value ?? ""
                    if subrole == "AXCloseButton", let closeEdited = HandsAX.attribute(child, "AXEdited") as? Bool {
                        if state.edited == nil || closeEdited { state.edited = closeEdited }
                    }
                    if ["AXStaticText", "AXMenuButton", "AXButton", "AXPopUpButton"].contains(role) {
                        let valueRead = HandsAX.readString(child, kAXValueAttribute)
                        let childTitleRead = HandsAX.readString(child, kAXTitleAttribute)
                        if !valueRead.ok && !childTitleRead.ok { badgeReadFailed = true; continue }
                        let label = (valueRead.value ?? childTitleRead.value ?? "")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if label.caseInsensitiveCompare("Edited") == .orderedSame
                            || label.range(of: #"(?:—|-)\s*Edited$"#, options: [.regularExpression, .caseInsensitive]) != nil {
                            sawBadge = true
                        }
                    }
                }
            } else if childrenErr != .noValue && childrenErr != .attributeUnsupported {
                badgeReadFailed = true
            }
            state.editedBadge = sawBadge ? true : (badgeReadFailed ? nil : false)
            let docRead = HandsAX.readString(window, "AXDocument")
            state.documentReadOK = docRead.ok
            if docRead.ok, let raw = docRead.value, !raw.isEmpty {
                state.document = raw
            }
            return state
        }

        static func confirmedSave(before: DocumentSaveState, after: DocumentSaveState) -> String? {
            if before.edited == true && after.edited == false { return "title_changed" }
            if before.editedBadge == true && after.editedBadge == false { return "title_changed" }
            if let a = before.title, let b = after.title, a != b,
               a.lowercased().contains("edited"), !b.lowercased().contains("edited") {
                return "title_changed"
            }
            if before.documentReadOK, let b = after.document, !b.isEmpty, before.document != b {
                return "title_changed"
            }
            return nil
        }

        /// Confirms that a clean document became dirty/edited after a drawing or editing gesture
        /// (for example a Preview Markup stroke flipping `AXEdited` or adding the titlebar "Edited" badge).
        static func confirmedDirty(before: DocumentSaveState, after: DocumentSaveState) -> String? {
            if before.edited == false && after.edited == true { return "title_changed" }
            if before.editedBadge == false && after.editedBadge == true { return "title_changed" }
            if let a = before.title, let b = after.title, a != b,
               !a.lowercased().contains("edited"), b.lowercased().contains("edited") {
                return "title_changed"
            }
            return nil
        }
    }

    /// Snapshot of Apple Notes state around a toolbar action such as pressing "New Note".
    /// Nil fields indicate unreadable Accessibility reads and never falsely confirm.
    struct NotesState: Equatable {
        var title: String?
        var focus: String?
        var focusRole: String?
        var focusValue: String?
        var noteCount: Int?
        var selectedNotes: [String]?

        static func read(pid: pid_t, window: AXUIElement) -> NotesState {
            var state = NotesState()
            let titleRead = HandsAX.readString(window, kAXTitleAttribute)
            if titleRead.ok { state.title = titleRead.value ?? "" }
            if let focused = HandsAX.focusedElement(pid: pid), HandsAX.belongs(focused, to: window),
               let node = HandsAX.node(focused) {
                state.focus = node.fingerprint + "#\(CFHash(node.element))"
                state.focusRole = node.role
                state.focusValue = node.valueText.map { "\($0.count):\($0.prefix(200)):\($0.suffix(200))" }
            }
            // Read the note list table/outline (skipping the sidebar folder list) for row count and selection.
            HandsAX.walk(window, budget: 0.08, maxNodes: 160) { node, _, _ in
                guard ["AXTable", "AXOutline"].contains(node.axRole), !HandsMacExecutor.isSidebar(node) else {
                    return !["AXTextArea", "AXWebArea"].contains(node.axRole)
                }
                if let rows = HandsAX.attribute(node.element, kAXRowsAttribute) as? [AXUIElement] {
                    state.noteCount = rows.count
                }
                let selected = (HandsAX.attribute(node.element, kAXSelectedRowsAttribute) as? [AXUIElement])
                    ?? (HandsAX.attribute(node.element, kAXSelectedChildrenAttribute) as? [AXUIElement])
                if let selected {
                    state.selectedNotes = selected.prefix(5).map { row in
                        let label = HandsAX.node(row)?.name ?? ""
                        return label.isEmpty ? "#\(CFHash(row))" : label + "#\(CFHash(row))"
                    }
                }
                return false
            }
            return state
        }

        static func confirmedChange(before: NotesState, after: NotesState) -> String? {
            if let a = before.title, let b = after.title, a != b { return "title_changed" }
            if let a = before.noteCount, let b = after.noteCount, b > a { return "selection_changed" }
            if let a = before.selectedNotes, let b = after.selectedNotes, a != b { return "selection_changed" }
            if let a = before.focus, let b = after.focus, a != b, after.focusRole == "textbox" { return "focus_changed" }
            if let a = before.focus, a == after.focus, after.focusRole == "textbox",
               let va = before.focusValue, let vb = after.focusValue, va != vb { return "value_changed" }
            return nil
        }
    }

    /// True when the element under a stroke is a graphical/non-AX canvas surface (such as Preview's image view)
    /// rather than a standard interactive control (button, textbox, slider, menu, etc.).
    static func isNonAXCanvas(axRole: String?, role: String?, readable: Bool, inMenu: Bool) -> Bool {
        guard !inMenu else { return false }
        if !readable { return false }
        let canvasAXRoles: Set<String> = ["AXImage", "AXCanvas", "AXScrollArea", "AXGroup", "AXLayoutArea", "AXUnknown"]
        if let axRole, canvasAXRoles.contains(axRole) { return true }
        if let role, ["img", "group", ""].contains(role) { return true }
        return false
    }

    /// Confirmation evidence for a `stroke` gesture on graphical canvases (such as Preview Markup):
    /// 1. Explicit AX evidence (`pointerEvidence`: created shape, opened sheet, etc.)
    /// 2. Measured zero-pixel-diff guard (`pixelsChanged == false` always stays unconfirmed)
    /// 3. Document dirty/edited state transition (`AXEdited` / titlebar "Edited" badge)
    /// 4. Canvas pixel diff when Screen Recording is available (`pixelsChanged == true`)
    /// 5. Honest canvas stroke confirmation when Screen Recording is off (`!screenRecordingAvailable`),
    ///    the full pointer down->drag->up completed cleanly without interruption or occlusion, and the
    ///    bound window is verified focused on a non-AX graphical canvas.
    /// Interrupted, occluded, failed, capture-failed, or zero-pixel-diff strokes stay unconfirmed.
    static func strokeEvidence(pointerEvidence: String?, dirtyBefore: DocumentSaveState?, dirtyAfter: DocumentSaveState?,
                               pixelsChanged: Bool?, screenRecordingAvailable: Bool = false,
                               completedCleanly: Bool, interrupted: Bool,
                               targetVerifiedFocused: Bool, isNonAXCanvas: Bool) -> String? {
        guard completedCleanly, !interrupted else { return nil }
        if let pointerEvidence { return pointerEvidence }
        if pixelsChanged == false { return nil }
        if let dirtyBefore, let dirtyAfter,
           let dirty = DocumentSaveState.confirmedDirty(before: dirtyBefore, after: dirtyAfter) {
            return dirty
        }
        if pixelsChanged == true { return "display_changed" }
        if !screenRecordingAvailable, targetVerifiedFocused, isNonAXCanvas { return "display_changed" }
        return nil
    }

    /// The evidence a pointer gesture (click_at, drag, stroke) may claim: only a change tied to what it hit or
    /// the path it drew. A window or sheet that opened, the hit control's own value or checked state, or a new
    /// element inside the path. A menu closing, or focus moving because Foveo brought the app forward, is
    /// never proof, so those leave the step `sent`.
    static func pointerEvidence(before: HandsObserved?, after: HandsObserved?, hitBefore: HitState?, hitAfter: HitState?,
                                createdInPath: Bool) -> String? {
        if let before, let after {
            if let a = before.windows, let b = after.windows, b > a { return "window_opened" }
            if let a = before.sheets, let b = after.sheets, b > a { return "sheet_opened" }
        }
        if let a = hitBefore, let b = hitAfter, a.readable, b.readable {
            if a.checked != nil, b.checked != nil, a.checked != b.checked { return "checked_changed" }
            if a.value != nil, b.value != nil, a.value != b.value { return "value_changed" }
        }
        return createdInPath ? "element_created_in_path" : nil
    }

    /// Background buttons need not own keyboard focus. Compare attributes
    /// on the very same native object, never an app-wide notification or
    /// the disappearance of a previously readable attribute.
    struct ControlState {
        let fingerprint: String
        let value: String?
        let checked: Bool?
        let selected: Bool?
        let expanded: Bool?

        static func read(_ element: AXUIElement) -> Self? {
            guard let node = HandsAX.node(element), !node.secure else { return nil }
            return Self(fingerprint: node.fingerprint, value: node.valueText, checked: node.checked,
                        selected: HandsAX.attribute(element, kAXSelectedAttribute) as? Bool,
                        expanded: HandsAX.attribute(element, kAXExpandedAttribute) as? Bool)
        }

        func change(on element: AXUIElement) -> String? {
            guard let after = Self.read(element), fingerprint == after.fingerprint else { return nil }
            if let checked, let next = after.checked, checked != next { return "checked_changed" }
            if let selected, let next = after.selected, selected != next { return "selection_changed" }
            if let expanded, let next = after.expanded, expanded != next { return "value_changed" }
            if let value, let next = after.value, value != next { return "value_changed" }
            return nil
        }
    }

    /// The hit control's value and checked state, read before and after a gesture.
    struct HitState: Equatable {
        var readable = false
        var value: String?
        var checked: Bool?

        static func read(_ element: AXUIElement?) -> HitState {
            guard let element, let node = HandsAX.node(element) else { return HitState() }
            return HitState(readable: true, value: node.valueText, checked: node.checked)
        }
    }

    /// Snapshot of a semantic drag source control (e.g. a 3D Chess piece or draggable button)
    /// so post-drag AX settle can confirm delayed renames, position moves, or removal cleanly.
    struct DragControlState: Equatable {
        var readable = false
        var name = ""
        var frame: CGRect?
        var value: String?
        var checked: Bool?

        static func read(_ element: AXUIElement?) -> DragControlState {
            guard let element, let node = HandsAX.node(element) else { return DragControlState() }
            return DragControlState(
                readable: true,
                name: node.name,
                frame: node.frame,
                value: node.valueText,
                checked: node.checked
            )
        }
    }

    /// Confirms a semantic drag when the dragged control disappeared, changed label (e.g.
    /// `"white pawn, e2"` -> `"white pawn, e4"`), moved noticeably, or updated value/checked state.
    static func dragControlEvidence(before: DragControlState?, after: DragControlState?, isGone: Bool) -> String? {
        guard let before, before.readable else { return nil }
        if isGone { return "element_gone" }
        guard let after, after.readable else { return nil }
        if !before.name.isEmpty, !after.name.isEmpty, before.name != after.name {
            return "display_changed"
        }
        if let a = before.frame, let b = after.frame,
           hypot(b.midX - a.midX, b.midY - a.midY) > 4 {
            return "display_changed"
        }
        if let a = before.checked, let b = after.checked, a != b {
            return "checked_changed"
        }
        if let a = before.value, let b = after.value, a != b {
            return "value_changed"
        }
        return nil
    }

    /// Every element of the window the walk could reach, and which of them lie in `box` (global points, top-left
    /// origin). nil when the walk was cut short: then nothing can be said to be new.
    static func elements(in window: AXUIElement, box: CGRect) -> (all: Set<HandsRefs.AXElementKey>, inBox: Set<HandsRefs.AXElementKey>)? {
        var all = Set<HandsRefs.AXElementKey>(), inBox = Set<HandsRefs.AXElementKey>()
        // Strict: an element that could not be read before would read as new after.
        let cut = HandsAX.walk(window, budget: 0.15, maxNodes: 3000, strict: true) { node, _, _ in
            let key = HandsRefs.AXElementKey(element: node.element)
            all.insert(key)
            if let frame = node.frame, frame.width >= 1, frame.height >= 1, frame.intersects(box) { inBox.insert(key) }
            return true
        }
        return cut ? nil : (all, inBox)
    }

    /// An element in the path after the gesture that was nowhere in the window before it.
    static func createdInPath(before: (all: Set<HandsRefs.AXElementKey>, inBox: Set<HandsRefs.AXElementKey>)?,
                              after: (all: Set<HandsRefs.AXElementKey>, inBox: Set<HandsRefs.AXElementKey>)?) -> Bool {
        guard let before, let after else { return false }
        return !after.inBox.subtracting(before.all).isEmpty
    }

    /// Text a key took away: the same text field kept focus, its text got shorter and is not empty, and the key
    /// was not one that deletes, cuts or undoes. Enter replacing a selected heading is this; Backspace is not.
    /// `replacing`: the length of a selection the plan made itself and this key typed over, which the text may
    /// lose (less the one character that went in). Lengths in UTF-16 units, as the selection range counts them.
    static func removedText(before: HandsObserved?, after: HandsObserved?, key: String, replacing: Int = 0, bundle: String = "") -> Bool {
        guard let before, let after, let a = before.valueCount, let b = after.valueCount, let focus = before.focus,
              focus == after.focus, b < a, b > 0 else { return false }
        if replacing > 0, a - b <= replacing - 1 { return false }
        return !HandsKeys.removes(key, inTerminal: HandsGuard.terminals.contains(bundle))
    }
}

/// What a key step does to text, read from its name ("Meta+Shift+Backspace", "Enter", "a").
enum HandsKeys {
    /// The base key and its modifiers.
    static func split(_ key: String) -> (mods: Set<String>, base: String) {
        var parts = key.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        let base = parts.popLast() ?? ""
        return (Set(parts), base)
    }

    /// Keys meant to take text away: Backspace and Delete in any chord, cut, undo/redo,
    /// and standard terminal clear/kill chords (Cmd+K, Ctrl+K/U/W/L) inside terminal apps.
    static func removes(_ key: String, inTerminal: Bool = false) -> Bool {
        let (mods, base) = split(key)
        if ["Backspace", "Delete"].contains(base) { return true }
        let lower = base.lowercased()
        if (mods.contains("Meta") || mods.contains("Control")) && ["x", "z"].contains(lower) { return true }
        if inTerminal {
            if mods == ["Meta"] && lower == "k" { return true }
            if mods == ["Control"] && ["k", "u", "w", "l"].contains(lower) { return true }
        }
        return false
    }

    /// A key that types over a selection: a printable character or Space without Meta or Control, Return,
    /// Backspace or Delete.
    static func replacesSelection(_ key: String) -> Bool {
        let (mods, base) = split(key)
        if ["Enter", "Backspace", "Delete"].contains(base) { return !mods.contains("Meta") && !mods.contains("Control") }
        guard !mods.contains("Meta"), !mods.contains("Control") else { return false }
        return base.count == 1 || base == "Space"
    }

    /// A browser shortcut that focuses a toolbar/find field and selects its existing contents
    /// (Cmd+L for the address bar, Cmd+F for the find bar).
    static func focusesAndSelects(_ key: String, inBrowser: Bool) -> Bool {
        guard inBrowser else { return false }
        let (mods, base) = split(key)
        guard mods == ["Meta"] else { return false }
        return ["l", "f"].contains(base.lowercased())
    }

    /// A key that only extends or makes a selection the plan then owns: Shift with a movement key,
    /// select all, or (in browsers) address/find bar focus-and-select chords (`Meta+l`, `Meta+f`).
    static func selects(_ key: String, inBrowser: Bool = false) -> Bool {
        let (mods, base) = split(key)
        if (mods.contains("Meta") || mods.contains("Control")) && base.lowercased() == "a" { return true }
        if focusesAndSelects(key, inBrowser: inBrowser) { return true }
        return mods.contains("Shift") && ["ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight", "Home", "End", "PageUp", "PageDown"].contains(base)
    }

    /// A printable key (a character or Space) with no Meta or Control: it types.
    static func types(_ key: String) -> Bool {
        let (mods, base) = split(key)
        return !mods.contains("Meta") && !mods.contains("Control") && (base.count == 1 || base == "Space")
    }
}
