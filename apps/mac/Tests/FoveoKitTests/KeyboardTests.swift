import AppKit
import SwiftUI
import Testing
@testable import FoveoKit

/// A key press, sent to a window the way AppKit sends one.
@MainActor
private func key(_ characters: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = [],
                 in window: NSWindow) throws -> NSEvent {
    try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                  windowNumber: window.windowNumber, context: nil, characters: characters,
                                  charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
}

@MainActor
private func press(_ characters: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = [],
                   in window: NSWindow) throws {
    window.sendEvent(try key(characters, code, flags, in: window))
}

/// An Edit menu command, walking the responder chain from whatever has the keyboard.
@MainActor
@discardableResult
private func command(_ name: String, in window: NSWindow) -> Bool {
    (window.firstResponder ?? window).tryToPerform(Selector((name)), with: nil)
}

@MainActor
private func recording(_ folder: TempFolder) throws -> Shot {
    let url = folder.url.appendingPathComponent("Screen Recording.mov")
    try SyntheticMovie.scenes(url, size: CGSize(width: 640, height: 360))
    return Shot(url: url)
}

@MainActor
private func still(_ folder: TempFolder, _ name: String = "shot.png") throws -> Shot {
    let url = folder.url.appendingPathComponent(name)
    let page = try ProofPage.render(.checkout, size: CGSize(width: 320, height: 200))
    try ImageFile.writePNG(page, to: url, pixelScale: 1)
    return Shot(url: url)
}

@MainActor
struct VideoUndoTests {
    @Test func everyEditUndoesAndRedoes() async throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let model = VideoEditorModel(shot: try recording(folder))
        model.attach()
        defer { model.detach() }
        await model.load()
        #expect(model.edits.frames.count >= VideoEdits.minFrames)
        #expect(!model.canUndo && !model.canRedo, "picking keyframes is not an edit")

        /// Runs one edit, then checks ⌘Z puts things exactly back and ⇧⌘Z does it again.
        func roundTrip(_ name: String, _ change: () -> Void) {
            let before = model.edits
            change()
            let after = model.edits
            #expect(after != before, "\(name) changed nothing")
            model.undo()
            #expect(model.edits == before, "undo \(name)")
            #expect(model.canRedo)
            model.redo()
            #expect(model.edits == after, "redo \(name)")
        }

        model.seek(2.2)
        roundTrip("add pin") { model.dropPin(x: 0.5, y: 0.5) }
        let pin = try #require(model.edits.pins.first?.id)
        model.selection = pin
        roundTrip("delete pin") { model.deleteSelection() }
        model.undo()

        roundTrip("add redaction") { model.redact(from: CGPoint(x: 0.1, y: 0.1), to: CGPoint(x: 0.4, y: 0.3)) }
        let box = try #require(model.edits.redactions.first?.id)
        roundTrip("delete redaction") { model.deleteRedaction(box) }

        let frame = try #require(model.edits.frames.first { !model.edits.isLocked($0) })
        roundTrip("exclude frame") { model.toggleFrame(frame.id) }
        roundTrip("include frame") { model.toggleFrame(frame.id) }

        model.seek(5.2)
        #expect(!model.edits.frames.contains { abs($0.time - 5.2) < VideoEdits.sameMoment })
        roundTrip("+ frame") { model.addFrame() }

        roundTrip("voice note heard") { model.addVoice([.init(time: 1, text: "When I click Upgrade")]) }
        let phrase = try #require(model.edits.voice.first?.id)
        model.endTyping()
        roundTrip("voice note edit") { model.updateVoice(phrase, "When I press Upgrade") }
        roundTrip("delete phrase") { model.deleteVoice(phrase) }

        // Everything since the first pin, unwound and saved, is an untouched recording again.
        while model.canUndo { model.undo() }
        #expect(model.edits.pins.isEmpty && model.edits.redactions.isEmpty && model.edits.voice.isEmpty)
        #expect(model.edits.frames.allSatisfy { $0.included && $0.reason != .manual })
        #expect(model.save())
        #expect(Markup.load(for: model.shot.url)?.video == model.edits)
    }

    @Test func oneVisitToANoteIsOneStepAndHistoryIsCapped() async throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let model = VideoEditorModel(shot: try recording(folder))
        model.dropPin(x: 0.5, y: 0.5)
        let id = try #require(model.edits.pins.first?.id)
        for text in ["F", "Fi", "Fix"] { model.updateNote(id, text) }
        model.undo()
        #expect(model.edits.pins.first?.note == "")
        model.redo()
        model.endTyping()
        model.updateNote(id, "Fix this")
        model.undo()
        #expect(model.edits.pins.first?.note == "Fix")
        model.updateNote(id, "Fix that")
        #expect(!model.canRedo, "a new edit drops the redo history")

        for i in 0..<(VideoEditorModel.maxUndoSteps + 20) {
            model.redact(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 0.1 + Double(i) / 1000, y: 0.1))
        }
        var steps = 0
        while model.canUndo { model.undo(); steps += 1 }
        #expect(steps == VideoEditorModel.maxUndoSteps)
    }

    @Test func keyframesThatArriveLateSurviveUndo() throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let url = try folder.file("clip.mov")
        let model = VideoEditorModel(shot: Shot(url: url, loadPreview: false))
        model.redact(from: .zero, to: CGPoint(x: 0.5, y: 0.5))
        model.adopt(keyframes: [.init(time: 0, reason: .start), .init(time: 3, reason: .end)])
        model.undo()
        #expect(model.edits.redactions.isEmpty)
        #expect(model.edits.frames.map(\.time) == [0, 3])
        model.redo()
        #expect(model.edits.redactions.count == 1 && model.edits.frames.count == 2)
    }
}

/// Keys and menu commands through the real windows. Serialized: the shortcuts sheet is shared.
@MainActor
@Suite(.serialized)
struct KeyboardRoutingTests {
    @Test func videoEditorKeys() async throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let model = VideoEditorModel(shot: try recording(folder))
        let controller = VideoEditorWindowController(model: model)
        let window = try #require(controller.window as? VideoHostWindow)
        defer { model.detach() }
        var closed = 0
        window.closeVideo = { closed += 1 }
        await model.load()

        try press("r", in: window)
        #expect(model.tool == .redact)
        try press("p", in: window)
        #expect(model.tool == .pin)

        let times = model.edits.frames.map(\.time)
        model.seek(0)
        try press("\u{F703}", KeyCode.right, [.numericPad, .function], in: window)
        #expect(model.time == times[1])
        try press("\u{F703}", KeyCode.right, [.numericPad, .function], in: window)
        #expect(model.time == times[2])
        try press("\u{F702}", KeyCode.left, [.numericPad, .function], in: window)
        #expect(model.time == times[1])
        try press("\u{F703}", KeyCode.right, [.shift], in: window)
        #expect(abs(model.time - (times[1] + 1)) < 0.05)
        try press("\u{F702}", KeyCode.left, [.option], in: window)
        #expect(abs(model.time - (times[1] + 0.9)) < 0.05)

        let blocked = Outside.blocked.count
        try press(" ", KeyCode.space, in: window)
        #expect(Outside.blocked.dropFirst(blocked).contains("video-playback"), "Space plays, held back while inert")

        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        let beforeSend = Outside.blocked.count
        #expect(window.performKeyEquivalent(with: try key("\r", KeyCode.returnKey, .command, in: window)))
        #expect(Outside.blocked.dropFirst(beforeSend).contains("send-to-ai"), "⌘↩ sends")

        // Menu commands, from whatever has the keyboard: here, the editor's own content.
        #expect(window.makeFirstResponder(window.contentView))
        model.dropPin(x: 0.4, y: 0.4)
        let undo = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let delete = NSMenuItem(title: "Delete", action: Selector(("delete:")), keyEquivalent: "")
        #expect(window.validateMenuItem(undo) && window.validateMenuItem(delete))
        #expect(window.responds(to: Selector(("copy:"))))
        #expect(command("undo:", in: window))
        #expect(model.edits.pins.isEmpty && !window.validateMenuItem(undo))
        command("redo:", in: window)
        #expect(model.edits.pins.count == 1)

        // Delete and Backspace remove the selection; Esc lets go of it before it closes.
        let pin = try #require(model.edits.pins.first?.id)
        model.selection = pin
        try press("\u{7F}", KeyCode.delete, in: window)
        #expect(model.edits.pins.isEmpty)
        model.undo()
        model.selection = pin
        try press("\u{1b}", KeyCode.escape, in: window)
        #expect(model.selection == nil && closed == 0)
        try press("\u{1b}", KeyCode.escape, in: window)
        #expect(closed == 1)
        model.selection = pin
        #expect(window.performKeyEquivalent(with: try key("[", 33, .command, in: window)))
        #expect(model.selection == nil && closed == 1)
        #expect(window.performKeyEquivalent(with: try key("[", 33, .command, in: window)))
        #expect(closed == 2)
    }

    @Test func typingANoteKeepsEveryKeyAndItsOwnUndo() throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let model = VideoEditorModel(shot: Shot(url: try folder.file("clip.mov"), loadPreview: false))
        model.dropPin(x: 0.5, y: 0.5)
        model.tool = .redact
        let window = VideoHostWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                     styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.video = { model }
        var closed = false
        window.closeVideo = { closed = true }
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        text.allowsUndo = true
        window.contentView?.addSubview(text)
        #expect(window.makeFirstResponder(text))

        let pins = model.edits.pins
        try press("p", 35, in: window)
        try press(" ", KeyCode.space, in: window)
        try press("?", 44, .shift, in: window)
        try press("\u{7F}", KeyCode.delete, in: window)
        #expect(model.tool == .redact && model.edits.pins == pins)
        #expect(!KeyboardShortcuts.shared.isShown)
        #expect(!window.responds(to: Selector(("copy:"))) || text.responds(to: Selector(("copy:"))))

        #expect(text.string == "p ", "the field got the letters, and Backspace took back the ?")

        // ⌘Z in a note undoes the typing, never the pin.
        text.breakUndoCoalescing()
        text.insertText("hello", replacementRange: NSRange(location: 2, length: 0))
        text.breakUndoCoalescing()
        #expect(command("undo:", in: window))
        #expect(!text.string.contains("hello"))
        #expect(model.edits.pins == pins)

        // Esc leaves the note first.
        try press("\u{1b}", KeyCode.escape, in: window)
        #expect(window.firstResponder !== text && !closed)
        command("undo:", in: window)
        #expect(model.edits.pins.isEmpty, "out of the note, ⌘Z is the editor's again")
    }

    @Test func studioShortcuts() throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let state = StudioState(defaults: preferences.defaults)
        var captured: [HotKeys.Key] = []
        state.capture = { captured.append($0) }
        let controller = FoveoStudioWindow(state: state, index: LibraryIndex())
        let window = try #require(controller.window)
        func shortcut(_ letter: String) throws -> Bool {
            window.performKeyEquivalent(with: try key(letter, 0, .command, in: window))
        }

        #expect(try shortcut("2"))
        #expect(state.page == .inbox)
        #expect(try shortcut("1"))
        #expect(state.page == .captures(.all))
        state.navigate(.captures(.starred))
        state.query = "weekly"
        #expect(try shortcut("1"))
        #expect(state.page == .captures(.starred) && state.query == "weekly", "⌘1 keeps your filter")

        #expect(try shortcut("f"))
        #expect(state.searchFocusRequest == 1)
        _ = try shortcut("r")
        #expect(state.inboxRefreshRequest == 0, "⌘R is the Inbox's")
        _ = try shortcut("2")
        #expect(try shortcut("r"))
        #expect(state.inboxRefreshRequest == 1)
        #expect(try shortcut("n"))
        #expect(captured == [.pin])

        #expect(try shortcut("3"))
        #expect(state.page == .hands)
        _ = try shortcut("f")
        #expect(state.searchFocusRequest == 1, "nothing to search in Hands")
        #expect(try shortcut(","))
        #expect(state.page == .settings(.general))
        _ = try shortcut("r")
        #expect(state.inboxRefreshRequest == 1, "nothing to refresh in Settings")
        state.navigate(.settings(.connections))
        #expect(try shortcut("1"))
        #expect(try shortcut(","))
        #expect(state.page == .settings(.connections), "⌘, opens the tab you used last")

        state.edit(try still(folder))
        #expect(state.editor != nil)
        _ = try shortcut("f")
        #expect(state.searchFocusRequest == 1, "nothing to search in the editor")
        #expect(try shortcut("1"))
        #expect(state.editor == nil && state.page == .captures(.all))
    }

    @Test func commandFPutsTheKeyboardInSearch() async throws {
        Outside.makeInert()
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let state = StudioState(defaults: preferences.defaults)
        let controller = FoveoStudioWindow(state: state, index: LibraryIndex())
        let window = try #require(controller.window)
        for page in [StudioPage.captures(.all), .inbox] {
            state.navigate(page)
            window.makeFirstResponder(nil)
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            #expect(!(window.firstResponder is NSText))
            #expect(window.performKeyEquivalent(with: try key("f", 3, .command, in: window)))
            try await Task.sleep(for: .milliseconds(300))
            #expect(window.firstResponder is NSText, "no search focus on \(page)")
        }
    }

    @Test func questionMarkAndCommandSlashToggleTheSheet() throws {
        Outside.makeInert()
        KeyboardShortcuts.shared.close()
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let state = StudioState(defaults: preferences.defaults)
        let controller = FoveoStudioWindow(state: state, index: LibraryIndex())
        let window = try #require(controller.window)

        let blocked = Outside.blocked.count
        try press("?", 44, .shift, in: window)
        #expect(KeyboardShortcuts.shared.isShown)
        #expect(Outside.blocked.dropFirst(blocked).contains("shortcuts"))
        try press("?", 44, .shift, in: window)
        #expect(!KeyboardShortcuts.shared.isShown)

        let menu = NSMenu()
        menu.addItem(MainMenu.shortcutsItem())
        #expect(menu.items[0].keyEquivalent == "/" && menu.items[0].keyEquivalentModifierMask == .command)
        menu.performActionForItem(at: 0)
        #expect(KeyboardShortcuts.shared.isShown)
        menu.performActionForItem(at: 0)
        #expect(!KeyboardShortcuts.shared.isShown)

        let titles = [ShortcutSection.global, .window, .screenshot, .video].map(\.title)
        #expect(titles == ["Global Capture", "Foveo Window", "Screenshot Editor", "Video Editor"])
        for section in [ShortcutSection.window, .screenshot, .video] {
            #expect(Set(section.rows.map(\.action)).count == section.rows.count)
        }
    }

    @Test func screenshotEditorShortcutsAreUnchanged() async throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let model = try #require(EditorModel(shot: try still(folder)))
        let controller = EditorWindowController(model: model)
        let window = try #require(controller.window)
        let canvas = controller.canvas
        var closed = false
        canvas.onDone = { closed = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        try #require(canvas.window === window)
        #expect(window.makeFirstResponder(canvas))

        for (letter, tool) in [("a", Tool.arrow), ("b", .rect), ("r", .redact), ("c", .crop), ("t", .text),
                               ("h", .highlighter), ("p", .counter)] {
            try press(letter, in: window)
            #expect(model.tool == tool, "\(letter)")
        }
        for (number, size) in [("1", StrokeSize.thin), ("3", .thick), ("2", .medium)] {
            try press(number, in: window)
            #expect(model.strokeSize == size)
        }

        model.checkpoint()
        let box = Annotation(tool: .rect, points: [CGPoint(x: 10, y: 10), CGPoint(x: 60, y: 60)], color: .coral, width: 3)
        model.markup.items.append(box)
        model.selection = box.id
        try press("\u{F703}", KeyCode.right, [.numericPad, .function], in: window)
        #expect(model.markup.items.first?.start == CGPoint(x: 11, y: 10))
        try press("\u{7F}", KeyCode.delete, in: window)
        #expect(model.markup.items.isEmpty)
        #expect(command("undo:", in: window))
        #expect(model.markup.items.count == 1)
        #expect(command("redo:", in: window))
        #expect(model.markup.items.isEmpty)

        let blocked = Outside.blocked.count
        try press("\r", KeyCode.returnKey, .command, in: window)
        #expect(Outside.blocked.dropFirst(blocked).contains("send-to-ai"))
        try press("\u{1b}", KeyCode.escape, in: window)
        #expect(closed)
    }

    /// The Foveo window's Undo still belongs to whatever you're typing in.
    @Test func studioTextFieldsKeepTheirOwnUndo() throws {
        Outside.makeInert()
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let controller = FoveoStudioWindow(state: StudioState(defaults: preferences.defaults), index: LibraryIndex())
        let window = try #require(controller.window)
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        text.allowsUndo = true
        window.contentView?.addSubview(text)
        #expect(window.makeFirstResponder(text))
        text.insertText("hello", replacementRange: NSRange(location: 0, length: 0))
        text.breakUndoCoalescing()
        #expect(command("undo:", in: window))
        #expect(text.string == "")
        #expect(command("redo:", in: window))
        #expect(text.string == "hello")
    }
}
