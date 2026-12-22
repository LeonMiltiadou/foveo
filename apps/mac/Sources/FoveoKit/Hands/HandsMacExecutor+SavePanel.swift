import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// Keys that AppKit's XPC-backed Open/Save panels and Go to Folder popovers route through the
    /// front responder chain (HID tap) rather than a host-PID-targeted CGEvent.
    static let panelNavigationKeys: Set<String> = [
        "Enter", "Return", "Escape", "Tab",
        "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
    ]

    /// True when the window title or focused control identifies a Go to Folder sheet or popover.
    static func isGoToFolderContext(windowTitle: String, fieldName: String, fieldIdentifier: String, fieldRole: String) -> Bool {
        let titleWords = HandsRules.words(windowTitle).joined(separator: " ")
        if titleWords == "go to folder" || titleWords == "go to the folder" { return true }
        let idLower = fieldIdentifier.lowercased()
        if idLower.contains("pathtextfield") || idLower.contains("gotofolder") || idLower.contains("go_to_folder") {
            return true
        }
        let nameLower = fieldName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["textbox", "combobox", "searchbox"].contains(fieldRole),
           nameLower.contains("pathtextfield") || nameLower == "go to folder" || nameLower == "go to the folder" {
            return true
        }
        return false
    }

    /// Pure classifier for standalone AppKit `NSOpenPanel` / `NSSavePanel` windows (such as TextEdit's
    /// `window "Open"` or standalone Export dialogs) that are not attached as a sheet to a document window.
    /// Ordinary document windows always return `false`.
    static func isStandaloneFilePanelWindow(
        bundle: String,
        windowIdentifier: String,
        windowTitle: String,
        windowSubrole: String,
        hasCancelButton: Bool,
        hasConfirmButton: Bool,
        hasFilePanelControl: Bool
    ) -> Bool {
        if HandsWindows.isPanelService(bundle: bundle) { return true }
        let idLower = windowIdentifier.lowercased()
        if idLower.contains("open-panel") || idLower.contains("save-panel")
            || idLower.contains("nsopenpanel") || idLower.contains("nssavepanel") {
            return true
        }
        guard hasCancelButton && hasConfirmButton && hasFilePanelControl else { return false }
        return windowSubrole == "AXDialog" || windowSubrole == "AXSystemDialog"
            || windowSubrole == "AXStandardWindow" || windowSubrole.isEmpty
            || ["open", "save", "save as", "export", "choose", "import"].contains(
                windowTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            )
    }

    /// True when `bound.window` is a standalone `NSOpenPanel` / `NSSavePanel` (even when `CGWindowList`
    /// does not list a separate `openAndSavePanelService` companion window).
    func isStandaloneFilePanel(_ bound: Bound) -> Bool {
        guard bound.panel == nil, bound.attachedSheet == nil else { return false }
        if HandsWindows.isPanelService(bundle: bound.bundle) { return true }
        let windowID = HandsAX.string(bound.window, kAXIdentifierAttribute) ?? ""
        let windowTitle = HandsAX.string(bound.window, kAXTitleAttribute) ?? bound.title
        let windowSubrole = HandsAX.string(bound.window, kAXSubroleAttribute) ?? ""
        if Self.isStandaloneFilePanelWindow(
            bundle: bound.bundle, windowIdentifier: windowID, windowTitle: windowTitle,
            windowSubrole: windowSubrole, hasCancelButton: false, hasConfirmButton: false, hasFilePanelControl: false
        ) {
            return true
        }
        let confirmTitles: Set<String> = ["open", "save", "export", "choose", "import", "select"]
        var hasCancel = HandsAX.related(bound.window, kAXCancelButtonAttribute).flatMap { HandsAX.node($0)?.name.lowercased() } == "cancel"
        var hasConfirm = HandsAX.related(bound.window, kAXDefaultButtonAttribute).flatMap { HandsAX.node($0)?.name.lowercased() }.map { confirmTitles.contains($0) } == true
        var hasPanelControl = false
        HandsAX.walk(bound.window, budget: 0.06, maxNodes: 80) { node, depth, _ in
            if depth == 0 { return true }
            let idLower = node.identifier.lowercased()
            if idLower.contains("nssavepanel") || idLower.contains("nsopenpanel")
                || idLower.contains("open-panel") || idLower.contains("save-panel")
                || idLower.contains("nsnav") {
                hasPanelControl = true
            }
            if node.axRole == "AXBrowser" || node.subrole == "AXSourceList" {
                hasPanelControl = true
            }
            if SavePanel.isWherePopUp(axRole: node.axRole, name: node.name, identifier: node.identifier,
                                      said: node.said, titleLabel: nil) {
                hasPanelControl = true
            }
            if node.axRole == "AXButton" {
                let lower = node.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lower == "cancel" { hasCancel = true }
                if confirmTitles.contains(lower) { hasConfirm = true }
                if ["new folder", "new document", "show options", "options"].contains(lower) { hasPanelControl = true }
            }
            if hasCancel && hasConfirm && hasPanelControl { return false }
            return !["AXRow", "AXCell", "AXMenu", "AXWebArea", "AXTextArea"].contains(node.axRole)
        }
        return Self.isStandaloneFilePanelWindow(
            bundle: bound.bundle, windowIdentifier: windowID, windowTitle: windowTitle,
            windowSubrole: windowSubrole, hasCancelButton: hasCancel, hasConfirmButton: hasConfirm,
            hasFilePanelControl: hasPanelControl
        )
    }

    /// Pure routing decision for `key` steps: returns `nil` (post via HID tap / front responder)
    /// when targeting an XPC-backed Open/Save panel, standalone NSOpenPanel/NSSavePanel, or Go to Folder
    /// sheet/popover; otherwise returns `pid`.
    static func keyEventRecipient(
        key: String,
        pid: pid_t,
        bundle: String,
        hasSavePanel: Bool,
        savePanelInFolderPicker: Bool,
        isGoToFolder: Bool,
        hasPanelServiceCompanion: Bool,
        isStandaloneFilePanel: Bool = false
    ) -> pid_t? {
        let chord = HandsRules.chord(key)
        let isNavKey = panelNavigationKeys.contains(key) || panelNavigationKeys.contains(chord)
        let isGoToShortcut = chord == SavePanel.goToFolder
        if hasSavePanel {
            if savePanelInFolderPicker {
                return isNavKey ? nil : pid
            }
            return isGoToShortcut ? nil : pid
        }
        if isGoToFolder || HandsWindows.isPanelService(bundle: bundle) || hasPanelServiceCompanion || isStandaloneFilePanel {
            return (isNavKey || isGoToShortcut) ? nil : pid
        }
        return pid
    }

    func hasPanelServiceCompanion(_ bound: Bound) -> Bool {
        if HandsWindows.isPanelService(bundle: bound.bundle) { return true }
        let container = bound.attachedSheet?.sheet ?? bound.window
        let subrole = HandsAX.string(container, kAXSubroleAttribute) ?? ""
        let targetFrame: CGRect? = {
            if let attached = bound.attachedSheet,
               let origin = HandsAX.point(HandsAX.attribute(attached.sheet, kAXPositionAttribute)),
               let size = HandsAX.size(HandsAX.attribute(attached.sheet, kAXSizeAttribute)),
               size.width > 0, size.height > 0 {
                return CGRect(origin: origin, size: size)
            }
            return windowFrame(bound)
        }()
        let rows = HandsWindows.rows(CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID))
        return HandsWindows.hasPanelServiceOverlap(for: targetFrame, isStandardWindow: subrole == "AXStandardWindow", rows: rows)
    }

    func isGoToFolderTarget(_ bound: Bound, focused field: HandsNode?) -> Bool {
        let attachedTitle = bound.attachedSheet.flatMap { HandsAX.string($0.sheet, kAXTitleAttribute) } ?? ""
        let windowTitle = HandsAX.string(bound.window, kAXTitleAttribute) ?? bound.title
        let title = attachedTitle.isEmpty ? windowTitle : attachedTitle
        if Self.isGoToFolderContext(
            windowTitle: title,
            fieldName: field?.name ?? "",
            fieldIdentifier: field?.identifier ?? "",
            fieldRole: field?.role ?? ""
        ) {
            return true
        }
        // When focus has moved from PathTextField into the completions table/row of an untitled
        // Go to Folder popover window, inspect a small prefix of the non-standard container.
        let container = bound.attachedSheet?.sheet ?? bound.window
        let subrole = HandsAX.string(container, kAXSubroleAttribute) ?? ""
        guard subrole != "AXStandardWindow" else { return false }
        var matched = false
        _ = HandsAX.walk(container, budget: 0.05, maxNodes: 24, includeOffscreen: true) { item, _, _ in
            if Self.isGoToFolderContext(
                windowTitle: "",
                fieldName: item.name,
                fieldIdentifier: item.identifier,
                fieldRole: item.role
            ) {
                matched = true
                return false
            }
            if item.axRole == "AXStaticText" {
                let words = HandsRules.words(item.name).joined(separator: " ")
                if words == "go to folder" || words == "go to the folder" {
                    matched = true
                    return false
                }
            }
            return item.axRole != "AXTable" && item.axRole != "AXOutline" && item.axRole != "AXBrowser"
        }
        return matched
    }

    func shouldRouteKeyViaHID(_ key: String, bound: Bound, field: HandsNode?,
                              isGoToFolder: Bool? = nil, hasPanelCompanion: Bool? = nil,
                              standaloneFilePanel: Bool? = nil) -> Bool {
        if let panel = bound.panel {
            return panel.routesFolderKey(key)
        }
        let chord = HandsRules.chord(key)
        guard Self.panelNavigationKeys.contains(key) || Self.panelNavigationKeys.contains(chord) || chord == SavePanel.goToFolder else {
            return false
        }
        let goTo = isGoToFolder ?? isGoToFolderTarget(bound, focused: field)
        let companion = goTo ? false : (hasPanelCompanion ?? hasPanelServiceCompanion(bound))
        let standalone = (goTo || companion) ? false : (standaloneFilePanel ?? isStandaloneFilePanel(bound))
        return Self.keyEventRecipient(
            key: key,
            pid: bound.pid,
            bundle: bound.bundle,
            hasSavePanel: false,
            savePanelInFolderPicker: false,
            isGoToFolder: goTo,
            hasPanelServiceCompanion: companion,
            isStandaloneFilePanel: standalone
        ) == nil
    }

    /// True when a standalone modal/popover window (such as macOS Tahoe's Go to Folder) has closed or ordered out.
    func isStandaloneWindowDismissed(_ bound: Bound) -> Bool {
        if HandsAX.isGone(bound.window) { return true }
        if HandsWindows.presence(bound.id, pid: bound.pid) == false { return true }
        if !HandsWindows.list().contains(where: { $0.id == bound.id && $0.pid == bound.pid && $0.onScreen }) {
            if HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, bound.window) || HandsAX.windowID($0) == bound.id }) == true {
                return false
            }
            return true
        }
        return false
    }

    func awaitDismissal(deadline seconds: TimeInterval, settle: HandsSettle, check: () -> Bool) -> Bool {
        if check() { return true }
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while gate.isRunning, !gate.recentInput, ProcessInfo.processInfo.systemUptime < deadline {
            settle.wait(quiet: 0.02, cap: 0.04)
            if check() { return true }
        }
        return check()
    }

    /// AppKit can expose a Save sheet as the keyboard window. Only the single
    /// sheet attached to this document, with its own focused name field, counts.
    struct SavePanel {
        let sheet: AXUIElement
        let field: AXUIElement
        let save: AXUIElement
        let cancel: AXUIElement
        /// The parent Save sheet's name field preserved when binding a nested `location` (Go to Folder)
        /// sheet, so mid-plan dismissal of Go to Folder can unwind cleanly to the parent Save sheet.
        var parentField: AXUIElement?

        var location: AXUIElement?
        // Remember the transition, without making the new field addressable
        // until a separate semantic look confirms it is still the active one.
        var openedPicker: (sheet: AXUIElement, field: AXUIElement)?
        var needsLook = false

        static let goToFolder = HandsRules.chord("Meta+Shift+g")
        static let allowedKeys: Set<String> = ["Escape", "Enter", "Meta+a", goToFolder]
        static let folderAllowedKeys: Set<String> = [
            "Escape", "Enter", "Return", "Tab",
            "ArrowUp", "ArrowDown", "ArrowLeft", "ArrowRight",
            "Backspace", "Delete", "Meta+a", goToFolder,
        ]

        func allowsKey(_ key: String) -> Bool {
            let chord = HandsRules.chord(key)
            let allowed = location == nil ? Self.allowedKeys : Self.folderAllowedKeys
            return allowed.contains(key) || allowed.contains(chord)
        }

        /// True when an `AXPopUpButton` is an `NSSavePanel` / `NSOpenPanel` "Where:" destination popup
        /// rather than a format, encoding, sort, or view option popup.
        /// Checks explicit location identifiers and `Where:` title labels first so a valid folder named
        /// e.g. `"View"` or `"Format"` is never rejected.
        static func isWherePopUp(axRole: String, name: String, identifier: String, said: String, titleLabel: String?) -> Bool {
            guard axRole == "AXPopUpButton" else { return false }
            let idLower = identifier.lowercased()
            if idLower.contains("directory") || idLower.contains("where") || idLower.contains("location")
                || idLower.contains("folderpopup") || idLower.contains("pathpopup") {
                return true
            }
            let titleWords = HandsRules.words(titleLabel ?? "")
            if titleWords.contains("where") || titleWords.contains("location") || titleWords.contains("directory") {
                return true
            }
            let nonWhere: Set<String> = ["format", "encoding", "sort", "group", "view", "resolution", "quality", "color", "quartz", "depth"]
            let labelWords = HandsRules.words(([titleLabel ?? "", said, name]).joined(separator: " "))
            if labelWords.contains(where: nonWhere.contains) {
                return false
            }
            return labelWords.contains("where") || labelWords.contains("location") || labelWords.contains("directory")
        }

        /// Formats the concise destination header line placed near the top of `NSSavePanel` / `NSOpenPanel`
        /// outlines so agents always see the active folder even when the file browser is truncated (`partial: true`).
        static func formatDestinationSummary(folder: String?, path: String?) -> String? {
            let cleanFolder = folder.map { HandsAX.clean($0, 80) }.flatMap { $0.isEmpty ? nil : $0 }
            let cleanPath: String? = path.flatMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                if trimmed.hasPrefix("file://"), let url = URL(string: trimmed), url.isFileURL {
                    return HandsAX.clean(url.path, 200)
                }
                return HandsAX.clean(trimmed, 200)
            }
            if let cleanFolder, let cleanPath, cleanPath != cleanFolder {
                return "Where: \(cleanFolder) (path: \(cleanPath))"
            }
            if let cleanFolder { return "Where: \(cleanFolder)" }
            if let cleanPath { return "Where: \(cleanPath)" }
            return nil
        }

        /// Inspects a panel or sheet container (without traversing file browser rows) for its `Where:` popup
        /// and current destination folder / path summary.
        /// When `requireWhereSignal` is true (arbitrary non-SavePanel sheets), only emits a summary if an
        /// explicit `Where:` label/popup or file-panel structure is present.
        static func destinationInfo(in container: AXUIElement, requireWhereSignal: Bool = false) -> (popup: AXUIElement?, summary: String?) {
            func readPath(_ element: AXUIElement) -> String? {
                if let doc = HandsAX.string(element, "AXDocument"), !doc.isEmpty { return doc }
                if let url = HandsAX.attribute(element, "AXURL") as? URL, url.isFileURL { return url.path }
                if let raw = HandsAX.string(element, "AXURL"), !raw.isEmpty { return raw }
                return nil
            }
            var explicitPopUp: HandsNode?
            var fallbackPopUp: HandsNode?
            var sawWhereLabel = false
            var sawPanelSignal = false
            var exposedPath = readPath(container)
            HandsAX.walk(container, budget: 0.1, maxNodes: 96) { node, depth, _ in
                if depth == 0 { return true }
                let idLower = node.identifier.lowercased()
                if idLower.contains("nssavepanel") || idLower.contains("nsopenpanel") || idLower.contains("nsnav")
                    || node.axRole == "AXBrowser" || node.subrole == "AXSourceList" {
                    sawPanelSignal = true
                }
                if node.axRole == "AXStaticText" {
                    let words = HandsRules.words(node.valueText ?? node.name)
                    if words == ["where"] { sawWhereLabel = true }
                }
                if node.axRole == "AXPopUpButton", node.frame?.isEmpty != true {
                    let titleLabel = node.titleElement.flatMap {
                        HandsAX.string($0, kAXValueAttribute) ?? HandsAX.string($0, kAXTitleAttribute)
                    }
                    if isWherePopUp(axRole: node.axRole, name: node.name, identifier: node.identifier,
                                    said: node.said, titleLabel: titleLabel) {
                        if explicitPopUp == nil { explicitPopUp = node }
                    } else if fallbackPopUp == nil {
                        let nonWhere: Set<String> = ["format", "encoding", "sort", "group", "view", "resolution", "quality", "color", "quartz", "depth"]
                        let labelWords = HandsRules.words((titleLabel ?? "") + " " + node.said)
                        if sawWhereLabel || (!labelWords.contains(where: nonWhere.contains) && !HandsRules.words(node.name).contains(where: nonWhere.contains)) {
                            fallbackPopUp = node
                        }
                    }
                    if exposedPath == nil {
                        exposedPath = readPath(node.element)
                    }
                }
                return !["AXBrowser", "AXOutline", "AXTable", "AXList", "AXRow", "AXSheet", "AXMenu"].contains(node.axRole)
                    && !HandsMacExecutor.isSidebar(node)
            }
            let chosen: HandsNode?
            if requireWhereSignal {
                chosen = explicitPopUp ?? ((sawWhereLabel || sawPanelSignal) ? fallbackPopUp : nil)
            } else {
                chosen = explicitPopUp ?? (sawWhereLabel ? fallbackPopUp : nil) ?? fallbackPopUp
            }
            let folder: String? = chosen.flatMap { popup in
                let val = popup.valueText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !val.isEmpty, val.lowercased() != "where", val.lowercased() != "where:" { return val }
                let nm = popup.name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !nm.isEmpty, nm.lowercased() != "where", nm.lowercased() != "where:" { return nm }
                return nil
            }
            let summary = formatDestinationSummary(folder: folder, path: exposedPath)
            return (chosen?.element, summary)
        }

        /// True when a nested sheet (such as a Save "already exists. Do you want to replace it?" alert)
        /// completes a strict Accessibility read with action buttons and no text/combo input field,
        /// distinguishing it from a Go to Folder picker. Partial or unreadable walks return `false`.
        static func isAlertSheet(_ candidate: AXUIElement) -> Bool {
            var buttons = 0
            var fields = 0
            let partial = HandsAX.walk(candidate, budget: 0.08, maxNodes: 48, strict: true, includeOffscreen: true) { item, _, _ in
                if ["AXTextField", "AXComboBox"].contains(item.axRole) { fields += 1; return false }
                if item.axRole == "AXButton" { buttons += 1 }
                return !["AXTable", "AXOutline", "AXBrowser"].contains(item.axRole)
            }
            return !partial && fields == 0 && buttons >= 1
        }

        /// AppKit puts the file browser before the collapse button in an
        /// expanded sheet. Find the panel controls without traversing any
        /// rows, leaving the ordinary outline budget for the file list.
        /// Keeps `[field, save, cancel, disclosure...]` first, followed by the `Where:` popup.
        func leadingControls() -> [AXUIElement] {
            guard location == nil else { return [field] }
            var controls = [field, save, cancel]
            HandsAX.walk(sheet, budget: 0.12, maxNodes: 96) { node, depth, _ in
                if depth == 0 { return true }
                if node.role == "disclosure", node.frame?.isEmpty != true {
                    controls.append(node.element)
                }
                return !["AXBrowser", "AXOutline", "AXTable", "AXList", "AXRow", "AXSheet", "AXMenu"].contains(node.axRole)
                    && !HandsMacExecutor.isSidebar(node)
            }
            if let wherePopup = Self.destinationInfo(in: sheet).popup,
               !controls.contains(where: { CFEqual($0, wherePopup) }) {
                controls.append(wherePopup)
            }
            return controls
        }

        func routesFolderKey(_ key: String) -> Bool {
            HandsMacExecutor.keyEventRecipient(
                key: key,
                pid: 1,
                bundle: "",
                hasSavePanel: true,
                savePanelInFolderPicker: location != nil,
                isGoToFolder: false,
                hasPanelServiceCompanion: false
            ) == nil
        }

        /// Pure check for whether a Save/Export sheet has cleanly detached from its parent window.
        /// Requires a live bound window, readable parent children and sheet lists with no remaining sheet,
        /// and either an invalid sheet element or positively verified detachment (readable focus and parent chain).
        static func dismissalConfirmed(boundWindowAlive: Bool, parentChildrenReadable: Bool,
                                       parentContainsSheet: Bool, parentSheetsReadable: Bool = true,
                                       parentSheetsEmpty: Bool, sheetIsGone: Bool,
                                       sheetDetachmentReadable: Bool = true,
                                       sheetStillFocused: Bool, sheetStillInsideParent: Bool) -> Bool {
            guard boundWindowAlive, parentChildrenReadable, !parentContainsSheet,
                  parentSheetsReadable, parentSheetsEmpty else {
                return false
            }
            if sheetIsGone { return true }
            guard sheetDetachmentReadable else { return false }
            return !sheetStillFocused && !sheetStillInsideParent
        }

        /// A failed AX read and a dismissed sheet can both yield an empty list.
        /// Require a live document and positive evidence the old sheet went away.
        func dismissed(_ bound: Bound) -> Bool {
            let target = location ?? sheet
            let parent = location == nil ? bound.window : sheet
            let boundAlive = HandsAX.windowID(bound.window) == bound.id
            let children = boundAlive ? (HandsAX.attribute(parent, kAXChildrenAttribute) as? [AXUIElement]) : nil
            let containsSheet = children?.contains(where: { CFEqual($0, target) }) ?? true
            var sheetsReadable = false
            var sheetsEmpty = false
            if boundAlive, let children {
                var rawSheets: CFTypeRef?
                let err = AXUIElementCopyAttributeValue(parent, "AXSheets" as CFString, &rawSheets)
                let attrReadable = err == .success || err == .noValue || err == .attributeUnsupported
                let attrEmpty = err != .success || (rawSheets as? [AXUIElement])?.isEmpty ?? true
                var childSheetFound = false
                var childRolesReadable = true
                for child in children {
                    let role = HandsAX.readString(child, kAXRoleAttribute)
                    if !role.ok { childRolesReadable = false; break }
                    if role.value == "AXSheet" { childSheetFound = true; break }
                }
                sheetsReadable = attrReadable && childRolesReadable
                sheetsEmpty = attrEmpty && !childSheetFound
            }
            let isGone = HandsAX.isGone(target)
            var detachmentReadable = isGone
            var stillFocused = false
            var stillInside = false
            if boundAlive && !isGone {
                let app = AXUIElementCreateApplication(bound.pid)
                HandsAX.setTimeout(app)
                var rawFocused: CFTypeRef?
                let focusErr = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &rawFocused)
                let focusReadable = focusErr == .success || focusErr == .noValue || focusErr == .attributeUnsupported
                if focusErr == .success, let focused = rawFocused,
                   CFGetTypeID(focused) == AXUIElementGetTypeID(),
                   CFEqual(focused as! AXUIElement, target) {
                    stillFocused = true
                }
                var parentChainReadable = true
                var cursor: AXUIElement? = target
                for _ in 0..<16 {
                    guard let current = cursor else { break }
                    var rawParent: CFTypeRef?
                    let parentErr = AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &rawParent)
                    if parentErr == .noValue || parentErr == .attributeUnsupported || parentErr == .invalidUIElement {
                        break
                    }
                    guard parentErr == .success else {
                        parentChainReadable = false
                        break
                    }
                    guard let next = rawParent, CFGetTypeID(next) == AXUIElementGetTypeID() else { break }
                    let parentEl = next as! AXUIElement
                    if CFEqual(parentEl, parent) {
                        stillInside = true
                        break
                    }
                    cursor = parentEl
                }
                detachmentReadable = focusReadable && parentChainReadable
            }
            return Self.dismissalConfirmed(
                boundWindowAlive: boundAlive,
                parentChildrenReadable: children != nil,
                parentContainsSheet: containsSheet,
                parentSheetsReadable: sheetsReadable,
                parentSheetsEmpty: sheetsEmpty,
                sheetIsGone: isGone,
                sheetDetachmentReadable: detachmentReadable,
                sheetStillFocused: stillFocused,
                sheetStillInsideParent: stillInside
            )
        }

        static func read(_ bound: Bound, previous: SavePanel?) -> SavePanel? {
            let sheets = HandsWindows.sheetElements(of: bound.window)
            // Go to Folder has its own focused field. Only a new look at the
            // single child sheet of the previously identified Save panel may bind it.
            if let previous, sheets.count == 1, let sheet = sheets.first, CFEqual(sheet, previous.sheet),
               let field = HandsAX.focusedElement(pid: bound.pid),
               let child = previous.folderSheet(field: field), HandsAX.pid(child) == bound.pid,
               HandsAX.isInside(field, child),
               let node = HandsAX.node(field), ["textbox", "combobox"].contains(node.role),
               node.focused, !node.secure, !node.refuses {
                let panel = SavePanel(sheet: sheet, field: field, save: previous.save, cancel: previous.cancel,
                                      parentField: previous.parentField ?? previous.field,
                                      location: child, openedPicker: previous.openedPicker)
                return panel.current(bound) ? panel : nil
            }
            guard sheets.count == 1, let sheet = sheets.first, HandsAX.pid(sheet) == bound.pid,
                  let field = HandsAX.focusedElement(pid: bound.pid), HandsAX.isInside(field, sheet),
                  let node = HandsAX.node(field), node.axRole == "AXTextField", node.role == "textbox",
                  !node.secure, !node.refuses, node.focused else { return nil }
            var save = HandsAX.related(sheet, kAXDefaultButtonAttribute)
            var cancel = HandsAX.related(sheet, kAXCancelButtonAttribute)
            if save == nil || cancel == nil {
                HandsAX.walk(sheet, budget: 0.18, maxNodes: 240) { item, _, _ in
                    if item.axRole == "AXButton" {
                        if item.name == "Save" { save = item.element }
                        if item.name == "Cancel" { cancel = item.element }
                    }
                    return !["AXScrollArea", "AXTable", "AXOutline", "AXBrowser"].contains(item.axRole)
                }
            }
            guard let save, let cancel, HandsAX.isInside(save, sheet), HandsAX.isInside(cancel, sheet),
                  HandsAX.node(save)?.name == "Save", HandsAX.node(cancel)?.name == "Cancel",
                  node.identifier.lowercased().contains("save") || node.name.lowercased().contains("save as")
                    || node.identifier == "NSSavePanelNameField" else { return nil }
            return SavePanel(sheet: sheet, field: field, save: save, cancel: cancel)
        }

        private func folderSheet(field: AXUIElement) -> AXUIElement? {
            let nested = HandsWindows.sheetElements(of: sheet)
            guard nested.count == 1, let child = nested.first,
                  HandsWindows.sheetElements(of: child).isEmpty else { return nil }
            if let openedPicker {
                guard CFEqual(child, openedPicker.sheet), CFEqual(field, openedPicker.field) else { return nil }
            }
            // AppKit no longer announces Go to Folder on a repeat visit.
            // Without the prompt, require both objects captured at dispatch
            // and the complete native layout. Never inspect suggestion names.
            var prompt = false, table = false, unexpected = false
            var fields = 0, buttons = 0
            var layout = [String]()
            let partial = HandsAX.walk(child, budget: 0.2, maxNodes: 48, strict: true, includeOffscreen: true) { item, depth, parents in
                if depth == 1 { layout.append(item.axRole) }
                if item.identifier.lowercased().contains("gotofolder") { prompt = true }
                if depth > 0, item.axRole == "AXSheet" { unexpected = true; return false }
                switch item.axRole {
                case "AXSheet", "AXStaticText":
                    let label = HandsRules.words(item.name).joined(separator: " ")
                    if label == "go to folder" || label == "go to the folder" { prompt = true }
                case "AXTextField", "AXComboBox":
                    fields += 1
                    if !CFEqual(item.element, field) { unexpected = true }
                    return false
                case "AXButton" where depth == 1:
                    // The full AppKit tree includes a button beside the path
                    // field. It is never a press target in this nested sheet.
                    buttons += 1
                    return false
                case "AXScrollArea", "AXGroup": break
                case "AXTable":
                    if table || depth != 2 || parents.last?.axRole != "AXScrollArea" { unexpected = true }
                    table = true
                    return false
                case "AXScrollBar": return false
                default: unexpected = true
                }
                return true
            }
            let captured = openedPicker != nil && layout == ["AXStaticText", "AXButton", "AXTextField", "AXScrollArea"]
            guard !partial, !unexpected, fields == 1, buttons <= 1, table, prompt || captured else { return nil }
            return child
        }

        func attached(_ bound: Bound) -> Bool {
            guard HandsAX.windowID(bound.window) == bound.id, HandsAX.pid(sheet) == bound.pid,
                  HandsWindows.sheetElements(of: bound.window).contains(where: { CFEqual($0, sheet) }),
                  HandsAX.pid(field) == bound.pid, HandsAX.isInside(field, location ?? sheet),
                  HandsAX.string(field, kAXRoleAttribute) != nil else { return false }
            guard let location else { return true }
            return HandsWindows.sheetElements(of: sheet).contains(where: { CFEqual($0, location) })
        }

        /// Pure decision rule for mid-plan unwinding of a nested `location` (Go to Folder) sheet back
        /// to its parent Save sheet. Allows targeted parent-sheet actions (e.g. `press "Save"`,
        /// `requireFieldFocus == false`) to proceed immediately once the nested sheet has dismissed
        /// cleanly, while still blocking stale untargeted keyboard events (`requireFieldFocus == true`)
        /// unless explicitly re-focused on the parent Save field.
        static func canUnwindLocation(
            hasLocation: Bool,
            needsLook: Bool,
            locationDismissed: Bool,
            parentSheetAttached: Bool,
            parentNestedSheetsEmpty: Bool,
            parentControlsIntact: Bool,
            activeMatchesParent: Bool,
            requireFieldFocus: Bool,
            parentFieldFocused: Bool = false
        ) -> Bool {
            guard hasLocation, !needsLook, locationDismissed,
                  parentSheetAttached, parentNestedSheetsEmpty,
                  parentControlsIntact, activeMatchesParent else {
                return false
            }
            if !requireFieldFocus { return true }
            return parentFieldFocused
        }

        /// Returns a parent Save sheet `SavePanel` (`location == nil`) if `location` has cleanly
        /// dismissed while the parent Save sheet remains attached and intact; otherwise returns `self`.
        func unwound(in bound: Bound) -> SavePanel {
            guard !needsLook, location != nil, dismissed(bound) else { return self }
            let sheets = HandsWindows.sheetElements(of: bound.window)
            guard sheets.count == 1, CFEqual(sheets[0], sheet),
                  HandsAX.windowID(bound.window) == bound.id,
                  HandsAX.pid(sheet) == bound.pid,
                  HandsWindows.sheetElements(of: sheet).isEmpty,
                  HandsAX.isInside(save, sheet), HandsAX.isInside(cancel, sheet),
                  HandsAX.node(save)?.name == "Save", HandsAX.node(cancel)?.name == "Cancel" else {
                return self
            }
            return SavePanel(
                sheet: sheet,
                field: parentField ?? field,
                save: save,
                cancel: cancel,
                parentField: nil,
                location: nil,
                openedPicker: openedPicker,
                needsLook: false
            )
        }

        func current(_ bound: Bound, requireFieldFocus: Bool = true, executor: HandsMacExecutor? = nil) -> Bool {
            guard !needsLook else { return false }
            let sheets = HandsWindows.sheetElements(of: bound.window)
            guard sheets.count == 1, let now = sheets.first, CFEqual(now, sheet),
                  HandsAX.windowID(bound.window) == bound.id, HandsAX.pid(sheet) == bound.pid,
                  let active = HandsAX.focusedWindow(pid: bound.pid) else { return false }
            let sheetTargets = location.map { [sheet, $0] } ?? [sheet]
            let activeMatches: Bool = {
                if CFEqual(active, bound.window) || CFEqual(active, sheet) || location.map({ CFEqual(active, $0) }) == true {
                    return true
                }
                if let activeID = HandsAX.windowID(active),
                   HandsWindows.sheetIDs(of: bound.window, pid: bound.pid).contains(activeID) {
                    return true
                }
                if HandsWindows.matchesOwnedWindow(active, in: bound, allowUnobservedSheets: true) {
                    return true
                }
                return executor?.panelFocusMatches(bound, active: active, sheets: sheetTargets, hasPanelContext: true) ?? false
            }()
            guard activeMatches else { return false }
            let nested = HandsWindows.sheetElements(of: sheet)
            if let location {
                // Mid-plan Go-to-Folder dismissal unwind: when a targeted action on the parent Save sheet
                // (e.g. `press "Save"`, `requireFieldFocus == false`) runs right after Go to Folder closed,
                // verify the nested sheet is cleanly dismissed and the parent Save sheet is intact.
                // Untargeted keyboard input (`requireFieldFocus == true`) stays rejected so a stale Return
                // in a new plan can never accidentally fall through to Save.
                if !requireFieldFocus, nested.isEmpty, dismissed(bound) {
                    let parentControlsIntact = HandsAX.isInside(save, sheet) && HandsAX.isInside(cancel, sheet)
                        && HandsAX.node(save)?.name == "Save" && HandsAX.node(cancel)?.name == "Cancel"
                    return Self.canUnwindLocation(
                        hasLocation: true,
                        needsLook: needsLook,
                        locationDismissed: true,
                        parentSheetAttached: true,
                        parentNestedSheetsEmpty: true,
                        parentControlsIntact: parentControlsIntact,
                        activeMatchesParent: activeMatches,
                        requireFieldFocus: false
                    )
                }
                guard let owner = HandsAX.focusedElement(pid: bound.pid), CFEqual(owner, field),
                      HandsAX.isInside(field, location), HandsAX.pid(field) == bound.pid,
                      let node = HandsAX.node(field), node.focused, !node.secure, !node.refuses else { return false }
                // AppKit rebuilds the background panel as it displays path
                // completions. Only the exact previously identified child and
                // field may receive input. A new look must rebind Save afterwards.
                return nested.count == 1 && CFEqual(nested[0], location) && CFEqual(active, location)
                    && HandsAX.pid(location) == bound.pid && HandsWindows.sheetElements(of: location).isEmpty
                    && ["textbox", "combobox"].contains(node.role)
            }
            if requireFieldFocus {
                guard let owner = HandsAX.focusedElement(pid: bound.pid), CFEqual(owner, field),
                      HandsAX.isInside(field, sheet), HandsAX.pid(field) == bound.pid,
                      let node = HandsAX.node(field), node.focused, !node.secure, !node.refuses else { return false }
            }
            return nested.isEmpty && HandsAX.isInside(save, sheet) && HandsAX.isInside(cancel, sheet)
                && HandsAX.node(save)?.name == "Save" && HandsAX.node(cancel)?.name == "Cancel"
        }
    }

    /// Only observe the immediate result of the verified shortcut. Never
    /// authorize another child that later appears in the same Save panel.
    @discardableResult
    func observeFolderPicker(_ bound: Bound, input: Int64, pauses: Int64, settle: HandsSettle) -> Bool {
        guard let panel = bound.panel, panel.location == nil else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + 0.55
        var first: AXUIElement?
        let sheetID = HandsAX.windowID(panel.sheet)
        while gate.isRunning, gate.inputStamp == input, gate.observe().pauses == pauses, takeover.isActive,
              frontmostMatches(bound) {
            let nested = HandsWindows.sheetElements(of: panel.sheet)
            if let child = nested.first {
                guard nested.count == 1, HandsAX.pid(child) == bound.pid else { return false }
                if let first, !CFEqual(first, child) { return false }
                first = child
                if HandsAX.focusedWindow(pid: bound.pid).map({ CFEqual($0, child) }) == true,
                   let field = HandsAX.focusedElement(pid: bound.pid), HandsAX.isInside(field, child),
                   let node = HandsAX.node(field), ["textbox", "combobox"].contains(node.role),
                   node.focused, !node.secure, !node.refuses,
                   gate.isRunning, gate.inputStamp == input, gate.observe().pauses == pauses {
                    stateLock.withLock {
                        guard let prior = observations[bound.id]?.matching(bound)?.panel, prior.location == nil,
                              CFEqual(prior.sheet, panel.sheet), CFEqual(prior.field, panel.field) else { return }
                        observations[bound.id]?.panel?.openedPicker = (child, field)
                    }
                    return true
                }
            } else if let active = HandsAX.focusedWindow(pid: bound.pid),
                      HandsAX.string(active, kAXRoleAttribute) != "AXSheet",
                      let activeID = HandsAX.windowID(active),
                      activeID != bound.id, activeID != sheetID,
                      !CFEqual(active, bound.window), !CFEqual(active, panel.sheet) {
                return false
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { return false }
            settle.wait(quiet: 0.02, cap: 0.04)
        }
        return false
    }

    /// An observed attached sheet or same-app child modal/floating panel (such as Finder's
    /// Go to Folder sheet or an NSOpenPanel) bound to a parent document window after a look.
    /// Unexpected sheets that appear without a look still remain blocked until observed.
    struct AttachedSheet {
        let sheet: AXUIElement
        let windowID: CGWindowID?
        let isChildWindow: Bool
        let parentSheet: AXUIElement?

        init(sheet: AXUIElement, windowID: CGWindowID?, isChildWindow: Bool, parentSheet: AXUIElement? = nil) {
            self.sheet = sheet
            self.windowID = windowID
            self.isChildWindow = isChildWindow
            self.parentSheet = parentSheet
        }

        static func read(_ bound: Bound) -> AttachedSheet? {
            let sheets = HandsWindows.sheetElements(of: bound.window)
            if sheets.count == 1, let sheet = sheets.first,
               HandsAX.pid(sheet) == bound.pid {
                let nested = HandsWindows.sheetElements(of: sheet)
                if nested.isEmpty {
                    return AttachedSheet(sheet: sheet, windowID: HandsAX.windowID(sheet), isChildWindow: false)
                }
                if nested.count == 1, let alert = nested.first,
                   HandsAX.pid(alert) == bound.pid,
                   HandsWindows.sheetElements(of: alert).isEmpty,
                   SavePanel.isAlertSheet(alert) {
                    return AttachedSheet(sheet: alert, windowID: HandsAX.windowID(alert), isChildWindow: false, parentSheet: sheet)
                }
                return nil
            }
            guard sheets.isEmpty,
                  let active = HandsAX.focusedWindow(pid: bound.pid),
                  !CFEqual(active, bound.window),
                  HandsAX.pid(active) == bound.pid,
                  let activeID = HandsAX.windowID(active), activeID != bound.id,
                  HandsWindows.sheetElements(of: active).isEmpty,
                  HandsGuard.stop(pid: bound.pid, window: activeID, title: HandsAX.string(active, kAXTitleAttribute) ?? "", chromeHands: false) == nil else {
                return nil
            }
            let role = HandsAX.string(active, kAXRoleAttribute) ?? ""
            let subrole = HandsAX.string(active, kAXSubroleAttribute) ?? ""
            let modal = HandsAX.attribute(active, kAXModalAttribute) as? Bool == true
            let app = AXUIElementCreateApplication(bound.pid)
            HandsAX.setTimeout(app)
            let parentIsMain = HandsAX.related(app, kAXMainWindowAttribute).map { CFEqual($0, bound.window) } == true
            guard HandsWindows.isAttachedChild(role: role, subrole: subrole, modal: modal, isSheetOfParent: false, parentIsMain: parentIsMain) else {
                return nil
            }
            return AttachedSheet(sheet: active, windowID: activeID, isChildWindow: true)
        }

        func current(_ bound: Bound, executor: HandsMacExecutor? = nil) -> Bool {
            guard HandsAX.windowID(bound.window) == bound.id,
                  !HandsAX.isGone(sheet),
                  HandsAX.pid(sheet) == bound.pid,
                  HandsWindows.sheetElements(of: sheet).isEmpty else { return false }
            if !isChildWindow {
                let sheets = HandsWindows.sheetElements(of: bound.window)
                if let parentSheet {
                    guard sheets.count == 1, CFEqual(sheets[0], parentSheet) else { return false }
                    let nested = HandsWindows.sheetElements(of: parentSheet)
                    guard nested.count == 1, CFEqual(nested[0], sheet) else { return false }
                } else {
                    guard sheets.count == 1, CFEqual(sheets[0], sheet) else { return false }
                }
            }
            guard let active = HandsAX.focusedWindow(pid: bound.pid) else { return false }
            if CFEqual(active, sheet) || CFEqual(active, bound.window) || parentSheet.map({ CFEqual(active, $0) }) == true { return true }
            if let activeID = HandsAX.windowID(active) {
                if let windowID, windowID != bound.id, activeID == windowID { return true }
                if !isChildWindow, HandsWindows.sheetIDs(of: bound.window, pid: bound.pid).contains(activeID) { return true }
            }
            if HandsWindows.matchesOwnedWindow(active, in: bound, allowUnobservedSheets: true) { return true }
            let knownSheets = parentSheet.map { [sheet, $0] } ?? [sheet]
            return executor?.panelFocusMatches(bound, active: active, sheets: knownSheets, hasPanelContext: true) ?? false
        }

        /// Unwinds a dismissed nested sheet back to its `parentSheet` (or `nil` when returning to
        /// `bound.window`), returning `self` unchanged if still attached.
        func unwound(in bound: Bound) -> AttachedSheet? {
            guard dismissed(bound) else { return self }
            if let parentSheet {
                let sheets = HandsWindows.sheetElements(of: bound.window)
                guard sheets.count == 1, CFEqual(sheets[0], parentSheet),
                      HandsWindows.sheetElements(of: parentSheet).isEmpty else {
                    return self
                }
                return AttachedSheet(sheet: parentSheet, windowID: HandsAX.windowID(parentSheet), isChildWindow: false)
            }
            return nil
        }

        func dismissed(_ bound: Bound) -> Bool {
            if isChildWindow {
                if HandsAX.isGone(sheet) { return true }
                if let windowID, HandsWindows.presence(windowID, pid: bound.pid) == false { return true }
                if let windowID, !HandsWindows.list().contains(where: { $0.id == windowID && $0.pid == bound.pid && $0.onScreen }) {
                    return true
                }
                return false
            }
            if let parentSheet {
                if HandsAX.isGone(sheet) { return true }
                guard HandsAX.windowID(bound.window) == bound.id,
                      let children = HandsAX.attribute(parentSheet, kAXChildrenAttribute) as? [AXUIElement],
                      !children.contains(where: { CFEqual($0, sheet) }),
                      HandsWindows.sheetElements(of: parentSheet).isEmpty else { return false }
                return true
            }
            guard HandsAX.windowID(bound.window) == bound.id,
                  let children = HandsAX.attribute(bound.window, kAXChildrenAttribute) as? [AXUIElement],
                  !children.contains(where: { CFEqual($0, sheet) }),
                  HandsWindows.sheetElements(of: bound.window).isEmpty else { return false }
            return true
        }

        func owns(_ element: AXUIElement, in bound: Bound) -> Bool {
            guard current(bound) else { return false }
            if CFEqual(element, sheet) || HandsAX.isInside(element, sheet) || HandsAX.belongs(element, to: sheet) { return true }
            if let windowID, windowID != bound.id, HandsAX.pid(element) == bound.pid, HandsAX.windowID(element) == windowID { return true }
            return false
        }
    }
}
