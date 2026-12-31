import AppKit
import ApplicationServices

extension HandsMacExecutor {
    /// The UTF-16 range of the occurrence-th place `text` appears in `value`, case and width aside. Nil when it does not.
    static func occurrence(of text: String, in value: String, _ occurrence: Int) -> NSRange? {
        guard !text.isEmpty, occurrence >= 1 else { return nil }
        let haystack = value as NSString
        var from = 0
        for count in 1...occurrence {
            let found = haystack.range(of: text, options: [.caseInsensitive, .widthInsensitive], range: NSRange(location: from, length: haystack.length - from))
            guard found.location != NSNotFound else { return nil }
            if count == occurrence { return found }
            from = found.location + max(found.length, 1)
        }
        return nil
    }

    /// A formatter can turn "abc" into "ABC". Only a complete, explicit value
    /// for this editor can verify that result. General checks still run afterwards.
    func expectedEdit(_ step: JSONObject, editor: AXUIElement, bound: Bound) -> String? {
        guard let check = step["expect"] as? JSONObject, check.string("match") != "regex",
              let value = check["value"] as? String, !value.isEmpty else { return nil }
        if let target = check["target"] as? JSONObject {
            guard case .node(let named, _) = resolveNow(target, in: bound), CFEqual(named.element, editor) else { return nil }
        }
        return value
    }

    /// Tail/append verification for terminal scrollback buffers (and very large truncated AX values),
    /// where macOS pads grid lines or drops older scrollback lines as characters are appended.
    static func verifiedTerminalInsert(before: String?, after: String?, text: String) -> Bool {
        guard let after, !after.isEmpty, after != before else { return false }
        let normAfter = after.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let normBefore = (before ?? "").replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let normText = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let trimmedText = normText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedText.isEmpty {
            return normAfter.hasSuffix(normText) || normAfter == normBefore + normText
        }
        // Strip only trailing blank grid lines; preserve each line's content without erasing requested trailing spaces.
        let afterLines = normAfter.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let lastNonBlankIdx = afterLines.lastIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
            return false
        }
        if normText.contains("\n") {
            let wantedLines = normText.split(separator: "\n", omittingEmptySubsequences: true).map {
                String($0).trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }
            guard !wantedLines.isEmpty else { return false }
            // Restrict search to the newly added suffix after the unchanged prefix of `before` (if any),
            // and require every requested line to appear in order.
            let beforeLines = normBefore.split(separator: "\n", omittingEmptySubsequences: false).map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
            let nonBlankAfter = afterLines[...lastNonBlankIdx].map { $0.trimmingCharacters(in: .whitespaces) }
            var commonPrefix = 0
            while commonPrefix < beforeLines.count && commonPrefix < nonBlankAfter.count && beforeLines[commonPrefix] == nonBlankAfter[commonPrefix] {
                commonPrefix += 1
            }
            // Start at the last shared prompt line (which may have been extended by the first command).
            let startIdx = max(0, commonPrefix - 1)
            let searchText = nonBlankAfter[startIdx...].joined(separator: "\n")
            var cursor = searchText.startIndex
            for wanted in wantedLines {
                guard let found = searchText.range(of: wanted, range: cursor..<searchText.endIndex) else {
                    return false
                }
                cursor = found.upperBound
            }
            return true
        }
        let lastLine = afterLines[lastNonBlankIdx]
        // If requested text ends with whitespace, require the raw line (before padding strip) to preserve it,
        // rather than trimming the requested trailing space away.
        if normText.last?.isWhitespace == true {
            guard let range = lastLine.range(of: normText, options: .backwards) else { return false }
            let trailing = lastLine[range.upperBound...]
            return trailing.allSatisfy(\.isWhitespace)
        }
        let strippedLastLine = lastLine.replacingOccurrences(of: #"[ \t]+$"#, with: "", options: .regularExpression)
        return strippedLastLine.hasSuffix(normText)
    }

    /// Verification for rich multiline text views (such as Apple Notes' "Note Body Text View" `AXTextArea`)
    /// where macOS may normalize Unicode line/paragraph separators (`\u{2028}`/`\u{2029}`), non-breaking spaces,
    /// invisible direction/BOM marks (while preserving semantic joiners U+200C/U+200D), checklist attachment
    /// markers (`\u{FFFC}`), or append a trailing paragraph newline.
    /// Still rejects unchanged text, dropped characters or joiners, dropped requested boundary newlines,
    /// extra interior spaces, or missing lines.
    static func verifiedRichTextInsert(before: String?, after: String?, expected: String, text: String) -> Bool {
        guard let after else { return false }
        if HandsText.exact(after, expected) { return true }
        guard text.isEmpty || after != before else { return false }
        func cleanRich(_ raw: String, stripAttachments: Bool) -> String {
            var scalars = String.UnicodeScalarView()
            for s in raw.unicodeScalars {
                // Strip direction marks, ZWSP, and BOM only; preserve semantic joiners U+200C and U+200D.
                if HandsText.marks.contains(s.value) || s.value == 0x200B || s.value == 0xFEFF { continue }
                if stripAttachments && s.value == 0xFFFC { continue }
                if s == "\u{2028}" || s == "\u{2029}" {
                    scalars.append("\n")
                } else if s.value == 0x00A0 {
                    scalars.append(" ")
                } else {
                    scalars.append(s)
                }
            }
            return String(scalars)
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        }
        let normAfter = cleanRich(after, stripAttachments: false)
        let normExpected = cleanRich(expected, stripAttachments: false)
        if normAfter == normExpected { return true }
        if normAfter.hasPrefix(normExpected) {
            let tail = normAfter[normExpected.endIndex...]
            if !tail.isEmpty, tail.allSatisfy({ $0 == "\n" }) { return true }
        }
        let strippedAfter = cleanRich(after, stripAttachments: true)
        let strippedExpected = cleanRich(expected, stripAttachments: true)
        if strippedAfter == strippedExpected { return true }
        if strippedAfter.hasPrefix(strippedExpected) {
            let tail = strippedAfter[strippedExpected.endIndex...]
            if !tail.isEmpty, tail.allSatisfy({ $0 == "\n" }) { return true }
        }
        return false
    }

    func verifiedEdit(_ after: String?, expected: String, before: String?, formatted: String?) -> Bool {
        if HandsText.exact(after, expected) { return true }
        guard let before, let after, let formatted else { return false }
        return after != before && after == formatted
    }

    /// Web content and remote panels can publish text after their last input notification.
    /// Observe only the original field and editor, without replaying any input.
    func settledEdit(_ field: AXUIElement, editor: AXUIElement, bound: Bound, settle: HandsSettle,
                     expected: String, before: String?, formatted: String?, toolbar: ToolbarEdit? = nil) -> String? {
        let pauses = gate.observe().pauses
        func editorReady() -> Bool {
            // Suggestions can refresh again between the last key and readback.
            // Keep the original input stamp and caret checks through verification.
            if let toolbar {
                return CFEqual(field, editor) && inputBlocker(editor, bound, partial: true, toolbar: toolbar) == nil
            }
            return readyForInput(editor, bound)
        }
        let end = ProcessInfo.processInfo.systemUptime + 0.5
        repeat {
            guard gate.observe().pauses == pauses, editorReady() else { return nil }
            // The toolbar guard checked the field itself. Page controls and
            // panels may expose a separate backing field.
            if toolbar == nil {
                guard owns(field, in: bound), let current = HandsAX.node(field),
                      !current.secure, !current.refuses else { return nil }
            }
            let value = Self.readBack(field)
            if verifiedEdit(value, expected: expected, before: before, formatted: formatted) {
                guard editorReady(), gate.observe().pauses == pauses else { return nil }
                return value
            }
            settle.wait(quiet: 0.02, cap: 0.04)
        } while ProcessInfo.processInfo.systemUptime < end
        return nil
    }

    /// AX focus and selection changes can arrive in a later renderer update.
    /// Only observe during this wait. Never refocus or reselect after takeover.
    func awaitFocus(_ element: AXUIElement, bound: Bound, settle: HandsSettle) -> AXUIElement? {
        let pauses = gate.observe().pauses
        let end = ProcessInfo.processInfo.systemUptime + 0.4
        while gate.isRunning, gate.observe().pauses == pauses {
            if let focused = keyboardFocus(bound, matching: element) { return focused }
            guard ProcessInfo.processInfo.systemUptime < end, keyboardWindow(bound),
                  owns(element, in: bound), Self.inWebArea(element) else { return nil }
            settle.wait(quiet: 0.02, cap: 0.04)
        }
        return nil
    }

    func selectionSettled(_ wanted: String, in element: AXUIElement, editor: AXUIElement,
                                  bound: Bound, settle: HandsSettle) -> Bool {
        let pauses = gate.observe().pauses
        let end = ProcessInfo.processInfo.systemUptime + 0.45
        while gate.isRunning, gate.observe().pauses == pauses, readyForInput(editor, bound), owns(element, in: bound) {
            if Self.selectedRange(element) == wanted { return true }
            guard ProcessInfo.processInfo.systemUptime < end else { break }
            settle.wait(quiet: 0.02, cap: 0.04)
        }
        return false
    }

    /// Selects text in a field through Accessibility: AXSelectedTextRange, confirmed by reading AXSelectedText back.
    /// A web field whose value Accessibility cannot read is not_supported: a pointer drag selects there.
    func selectText(_ step: JSONObject, in node: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval) -> Outcome {
        if node.secure { return Outcome(status: "not_run", stop: "secure_field") }
        let unsupported = Outcome(status: "failed", stop: "not_supported",
                                  detail: "Foveo cannot read or select the text of \(Self.describe(node)) through Accessibility. Use click_at and drag over the text instead.")
        // A one-line field takes a selection only while it is being edited: focus first.
        AXUIElementSetAttributeValue(node.element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard awaitFocus(node.element, bound: bound, settle: settle) != nil else { return focusFailure(bound) }
        guard let value = Self.readBack(node.element), !value.isEmpty || step["range"] != nil,
              settable(node.element, kAXSelectedTextRangeAttribute) else { return unsupported }
        let range: NSRange
        if let wanted = step["range"] as? JSONObject, let start = wanted["start"] as? Int, let length = wanted["length"] as? Int {
            guard start + length <= (value as NSString).length else {
                return Outcome(status: "failed", stop: "not_found", detail: "The field holds \((value as NSString).length) characters.")
            }
            range = NSRange(location: start, length: length)
        } else {
            let occurrence = step["occurrence"] as? Int ?? 1
            guard let found = Self.occurrence(of: step.string("text"), in: value, occurrence) else {
                return Outcome(status: "failed", stop: "not_found", detail: "That text is not in the field\(occurrence > 1 ? " \(occurrence) times" : "").")
            }
            range = found
        }
        var wanted = CFRange(location: range.location, length: range.length)
        if let failure = inputBlocker(node.element, bound) { return failure }
        guard let axRange = AXValueCreate(.cfRange, &wanted),
              axDone(AXUIElementSetAttributeValue(node.element, kAXSelectedTextRangeAttribute as CFString, axRange)) else {
            return Outcome(status: "failed", stop: "step_failed", detail: "The field did not take the selection.")
        }
        settle.wait(quiet: quiet)
        let expected = (value as NSString).substring(with: range)
        // The range asked for, holding the text asked for: an earlier selection of the same words is not it.
        let kept = selectionSettled("\(range.location):\(range.length)", in: node.element, editor: node.element,
                                    bound: bound, settle: settle) && Self.readBack(node.element) == value
        var out = kept && HandsAX.string(node.element, kAXSelectedTextAttribute) == expected
            ? Outcome(effect: "confirmed", evidence: "selection_changed")
            : (kept ? Outcome(effect: "unverified")
                : Outcome(status: "failed", stop: "step_failed", detail: "The field did not keep the selection."))
        out.focus = node.element
        return out
    }

    /// Fall back to keys only when the editor cannot accept a native replacement.
    /// A partially delivered string must never be replayed.
    func postText(_ text: String, editor: AXUIElement, bound: Bound, toolbar: ToolbarEdit? = nil) -> Outcome? {
        // Web views can drop a lone LF as a keypress. Compose a line break
        // with adjacent text where possible, and use CRLF for a break alone.
        // Never send a Return command, which can submit a form.
        let multiline = text.utf8.contains(10) || text.utf8.contains(13)
        let webLines = multiline && Self.inWebArea(editor)
        if webLines, HandsAX.string(editor, kAXRoleAttribute) != "AXTextArea",
           HandsAX.attribute(editor, "AXMultiline") as? Bool != true {
            return Outcome(status: "failed", stop: "not_supported",
                           detail: "This field does not expose a multiline editor. No text was sent.")
        }
        var progress = toolbar
        var started = false
        let chunks = HandsSynthetic.chunks(text)
        var index = 0
        while index < chunks.count {
            var units = chunks[index]
            index += 1
            if webLines, units == [10] || units == [13] || units == [13, 10] {
                if index < chunks.count, chunks[index].count == 1, chunks[index][0] >= 32 {
                    units = [10] + chunks[index]
                    index += 1
                } else {
                    units = [13, 10]
                }
            }
            guard gate.isRunning else { return Outcome(status: "unknown", interrupted: true) }
            guard let down = synthetic.unicode(units, down: true), let up = synthetic.unicode(units, down: false) else {
                return Outcome(status: "failed", stop: "fill_unverified")
            }
            var sent = [UniChar](repeating: 0, count: units.count), count = 0
            down.keyboardGetUnicodeString(maxStringLength: sent.count, actualStringLength: &count, unicodeString: &sent)
            guard count == units.count, sent == units else { return Outcome(status: "failed", stop: "fill_unverified") }
            if let failure = inputBlocker(editor, bound, partial: started, toolbar: progress) { return failure }
            post(down, pid: bound.pid)
            post(up, pid: bound.pid)
            progress?.written += units.count
            started = true
            Thread.sleep(forTimeInterval: 0.002)
        }
        return nil
    }

    func insert(_ text: String, into field: HandsNode, bound: Bound, settle: HandsSettle, quiet: TimeInterval,
                        formatted: String?) -> Outcome {
        let element = field.element
        // One selection replacement, in the app's own undo history. Never repeat a write the app accepted.
        let before = Self.readBack(element)
        let selection = Self.selectionRange(element)
        let initialRange = selection.map { "\($0.location):\($0.length)" }
        var expected: String?
        if let before, let range = selection, range.location >= 0, range.length >= 0,
           range.location <= before.utf16.count, range.length <= before.utf16.count - range.location {
            expected = (before as NSString).replacingCharacters(in: NSRange(location: range.location, length: range.length), with: text)
        }
        // Browser editors can display an AXSelectedText edit without
        // running their input handlers. Choose keys up front, as with fill.
        let toolbar = Self.browserToolbar(field, bundle: bound.bundle)
        if toolbar, text.utf8.contains(where: { $0 < 32 || $0 == 127 }) {
            return Outcome(status: "failed", stop: "not_supported", detail: "Use a separate key step for browser commands.")
        }
        let keyboardEdit = toolbar || Self.inWebArea(element)
        let richTextArea = !keyboardEdit && field.axRole == "AXTextArea"
        func matchesInsert(_ value: String?, expected: String) -> Bool {
            verifiedEdit(value, expected: expected, before: before, formatted: formatted)
                || (richTextArea && Self.verifiedRichTextInsert(before: before, after: value, expected: expected, text: text))
        }
        func settledRichInsert(expected: String) -> String? {
            if let immediate = Self.readBack(element), matchesInsert(immediate, expected: expected) {
                return immediate
            }
            let deadline = ProcessInfo.processInfo.systemUptime + 0.35
            while gate.isRunning, !gate.recentInput, readyForInput(element, bound),
                  ProcessInfo.processInfo.systemUptime < deadline {
                settle.wait(quiet: 0.02, cap: 0.04)
                if let now = Self.readBack(element), matchesInsert(now, expected: expected) {
                    return now
                }
            }
            return Self.readBack(element)
        }
        if keyboardEdit, expected == nil {
            return Outcome(status: "failed", stop: "fill_unverified", detail: "The insertion point is unreadable. No text was sent.")
        }
        if !keyboardEdit, settable(element, kAXSelectedTextAttribute) {
            guard Self.selectedRange(element) == initialRange, readyForInput(element, bound) else { return focusFailure(bound) }
            let write = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString)
            settle.wait(quiet: quiet)
            let after: String?
            if richTextArea {
                let richTarget = expected ?? ((before ?? "") + text)
                after = settledRichInsert(expected: richTarget)
            } else {
                after = Self.readBack(element)
            }
            guard readyForInput(element, bound) else { return focusFailure(bound, "Focus changed during the edit. Check the result.") }
            if let expected, matchesInsert(after, expected: expected) { return Outcome.read(after != before ? "value_changed" : nil) }
            if write != .attributeUnsupported || after != before {
                if expected == nil,
                   after == (before ?? "") + text || after == text
                    || (richTextArea && (Self.verifiedRichTextInsert(before: before, after: after, expected: (before ?? "") + text, text: text)
                                         || Self.verifiedRichTextInsert(before: before, after: after, expected: text, text: text))) {
                    return Outcome.read("value_changed")
                }
                return Outcome(status: "failed", stop: "fill_unverified", detail: "Check the edit before continuing. Foveo did not type it a second time.")
            }
        }
        guard canPost else { return Outcome(status: "failed", stop: "not_editable") }
        if HandsGuard.secureInputOn { return Outcome(status: "not_run", stop: "secure_input") }
        guard Self.selectedRange(element) == initialRange else { return focusFailure(bound, "The selection changed before typing.") }
        if keyboardEdit, Self.readBack(element) != before { return focusFailure(bound, "The editor changed before typing.") }
        var progress: ToolbarEdit?
        if toolbar, let before, let selection, expected != nil {
            progress = ToolbarEdit(before: before, range: selection, text: text,
                                   stamp: gate.inputStamp, pauses: gate.observe().pauses)
        }
        let dirtyBefore: HandsObserved.DocumentSaveState? = before == nil
            ? HandsObserved.DocumentSaveState.read(window: bound.window) : nil
        let canvasTypingSnapshot: (frame: CGRect, region: CGRect, masks: [CGRect], image: CGImage)? = {
            guard before == nil, !keyboardEdit, !isSecureInputActive,
                  HandsGuard.stop(pid: bound.pid, window: bound.id, title: bound.title, chromeHands: chromeHands) == nil,
                  let winFrame = windowFrame(bound),
                  let masks = secureFieldMasksNow(in: bound) else { return nil }
            let targetRect: CGRect = {
                if let f = field.frame, !f.isEmpty, f.width <= 400, f.height <= 200 {
                    return f.insetBy(dx: -16, dy: -16).intersection(winFrame)
                }
                return CGRect(x: winFrame.midX - 160, y: winFrame.midY - 96, width: 320, height: 192).intersection(winFrame)
            }()
            guard let img = HandsShot.captureRegion(window: bound.id, frame: winFrame, pid: bound.pid, region: targetRect, masks: masks) else {
                return nil
            }
            return (winFrame, targetRect, masks, img)
        }()
        if let stopped = postText(text, editor: element, bound: bound, toolbar: progress) { return stopped }
        // Address suggestions can rebuild just after the final character.
        settle.wait(quiet: toolbar ? max(quiet, 0.15) : quiet)
        progress?.written = text.utf16.count
        if let failure = inputBlocker(element, bound, partial: true, toolbar: progress) { return failure }
        let isTerminal = HandsGuard.terminals.contains(bound.bundle)
        let truncatedScrollback = isTerminal || (before?.utf16.count ?? 0) >= 4096
        if let expected {
            let after: String?
            if keyboardEdit {
                after = settledEdit(element, editor: element, bound: bound, settle: settle,
                                    expected: expected, before: before, formatted: formatted, toolbar: progress)
            } else if richTextArea {
                after = settledRichInsert(expected: expected)
            } else {
                after = Self.readBack(element)
            }
            if matchesInsert(after, expected: expected)
                || (truncatedScrollback && !keyboardEdit && Self.verifiedTerminalInsert(before: before, after: after, text: text)) {
                return Outcome.read(after != before ? "value_changed" : nil)
            }
            return Outcome(status: "failed", stop: "fill_unverified")
        }
        // No selection range on a display (e.g. Numbers custom canvas table).
        // Confirm via DocumentSaveState dirty transition OR bounded masked luma pixel diff before falling back to `sent`.
        guard let after = Self.readBack(element) else {
            guard before == nil else { return Outcome(status: "failed", stop: "fill_unverified") }
            if let dirtyBefore,
               HandsObserved.DocumentSaveState.confirmedDirty(
                   before: dirtyBefore,
                   after: HandsObserved.DocumentSaveState.read(window: bound.window)
               ) != nil {
                return Outcome.read("display_changed")
            }
            if let snap = canvasTypingSnapshot, gate.isRunning, !isSecureInputActive,
               let firstAfter = HandsShot.captureRegion(window: bound.id, frame: snap.frame, pid: bound.pid, region: snap.region, masks: snap.masks) {
                let firstDiff = HandsShot.lumaPixelsDiffer(snap.image, firstAfter, deltaThreshold: 14, minChangedPixels: 6)
                if firstDiff {
                    Thread.sleep(forTimeInterval: 0.08)
                    if gate.isRunning, !isSecureInputActive,
                       let secondAfter = HandsShot.captureRegion(window: bound.id, frame: snap.frame, pid: bound.pid, region: snap.region, masks: snap.masks),
                       HandsShot.lumaPixelsDiffer(snap.image, secondAfter, deltaThreshold: 14, minChangedPixels: 6) {
                        return Outcome.read("display_changed")
                    }
                }
            }
            return Outcome(effect: "sent")
        }
        let matched = after == text || after == (before ?? "") + text
            || (richTextArea && Self.verifiedRichTextInsert(before: before, after: after, expected: (before ?? "") + text, text: text))
            || (truncatedScrollback && Self.verifiedTerminalInsert(before: before, after: after, text: text))
        guard matched, after != before else {
            return Outcome(status: "failed", stop: "fill_unverified", detail: "The field did not confirm the complete text. Check for a partial edit before continuing.")
        }
        return Outcome.read("value_changed")
    }
}
