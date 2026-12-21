import AppKit
import ImageIO
import Testing
@testable import FoveoKit

/// Mac Hands in real third-party apps (Freeform, Notes, Messages, editors): Return that is only Return,
/// honest step effects, window pictures, palettes that are not "something covering", window sizes, refs that
/// survive a rebuilt list, named icon buttons, and a pill that stays calm between plans. Everything here is
/// silent: no window, no pointer, no capture. The same paths on a real window run in the lab host
/// (`HandsTests.macHandsReliabilityOnARealWindow`, on CI or with FOVEO_VISIBLE_TESTS=1).
@MainActor
struct HandsReliabilityTests {
    init() { Outside.makeInert() }

    // MARK: Return asks first only where it sends

    @Test func returnOnACanvasOrInADocumentIsNotSending() {
        // Freeform's board: focus on the canvas, no default button.
        #expect(HandsReturnContext(focusRole: "group", focusName: "Board", bundle: "com.apple.freeform").why == nil)
        // Nothing readable has focus, and no dialog: plain input.
        #expect(HandsReturnContext(focusRole: nil, bundle: "com.apple.freeform").why == nil)
        // A document body in a text editor, a note in Notes, a search field.
        #expect(HandsReturnContext(focusRole: "textbox", focusName: "", bundle: "com.apple.TextEdit").why == nil)
        #expect(HandsReturnContext(focusRole: "textbox", focusName: "Note Body", bundle: "com.apple.Notes").why == nil)
        #expect(HandsReturnContext(focusRole: "searchbox", focusName: "Search", bundle: "com.apple.finder").why == nil)
        // A search field runs a search, even in a chat app or beside a Send button.
        #expect(HandsReturnContext(focusRole: "searchbox", focusName: "Search", bundle: "com.tinyspeck.slackmacgap").why == nil)
        #expect(HandsReturnContext(focusRole: "searchbox", focusName: "Search messages", submitButton: "Send").why == nil)
        // A default button that does not send (Save, OK) is not a submit either.
        #expect(HandsReturnContext(focusRole: "textbox", defaultButton: "Save").why == nil)
    }

    @Test func returnThatSendsPaysOrDeletesAsksAndSaysWhy() throws {
        // A message composer: by app, by the field's own words, or by a Send button beside it.
        let messages = try #require(HandsReturnContext(focusRole: "textbox", focusName: "iMessage", bundle: "com.apple.MobileSMS").why)
        #expect(messages.contains("sends"))
        #expect(HandsReturnContext(focusRole: "textbox", focusName: "", focusPlaceholder: "Reply to thread", bundle: "com.example.app").why != nil)
        let slack = try #require(HandsReturnContext(focusRole: "textbox", focusName: "", submitButton: "Send now", bundle: "com.example.web").why)
        #expect(slack.contains("\"Send now\""))
        // A dialog whose default button deletes, and a focused Pay button.
        let dialog = try #require(HandsReturnContext(focusRole: "group", defaultButton: "Delete").why)
        #expect(dialog.contains("\"Delete\"") && dialog.contains("default button"))
        #expect(HandsReturnContext(focusRole: "button", focusName: "Pay now").why != nil)
        // An ordinary button with focus is not a submit.
        #expect(HandsReturnContext(focusRole: "button", focusName: "Pen").why == nil)
    }

    @Test func returnIsASubmitByRuleOnlyInATab() {
        let policy: JSONObject = [:]
        let enter: JSONObject = ["do": "key", "key": "Enter"]
        #expect(HandsRules.ruleTier(enter, policy: policy, surface: "browser") == "submit")
        #expect(HandsRules.ruleTier(enter, policy: policy) == "submit")
        #expect(HandsRules.ruleTier(enter, policy: policy, surface: "mac") == "write")
        // A chord that sends is a submit by rule everywhere, so preview and run agree.
        #expect(HandsRules.ruleTier(["do": "key", "key": "Meta+Enter"], policy: policy, surface: "mac") == "submit")
        #expect(HandsRules.ruleTier(["do": "key", "key": "Shift+Enter"], policy: policy, surface: "mac") == "write")
        #expect(HandsRules.ruleTier(["do": "key", "key": "Meta+Enter"], policy: policy, surface: "browser") == "submit")
        #expect(HandsRules.isSubmitKey("Shift+Enter") && !HandsRules.isSubmitKey("Escape"))
        // Words still decide on every surface: a key aimed at Send is a submit before anything runs.
        #expect(HandsRules.ruleTier(["do": "key", "key": "Space", "target": ["role": "button", "name": "Send"]], policy: policy, surface: "mac") == "submit")
    }

    /// The executor's own pill: which step, what and why, in the events the hubs turn into `asking`.
    @Test(.timeLimit(.minutes(1))) func anAskSaysWhichStepWhatAndWhy() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let bar = RecordingBar()
        executor.session = bar.session
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        var asked: JSONObject = [:]
        let lock = NSLock()
        sink.onEvent = { event in
            switch event.string("kind") {
            case "decision.request": executor.receive(["id": "d1", "kind": "decide", "plan_id": "p_ask", "step": 2, "decision": "ask_human"])
            case "step.asking":
                lock.withLock { asked = event }
                executor.answerPressed("allow")
            default: break
            }
        }
        executor.receive(Self.onMac("p_ask", [["do": "wait", "ms": 1], ["do": "wait", "ms": 1]], ask: [2]))
        let result = try await sink.next()
        #expect(result.string("status") == "done", "\(result)")
        let event = lock.withLock { asked }
        #expect(event["step"] as? Int == 2)
        #expect(event.string("do") == "wait")
        #expect(!event.string("what").isEmpty)
        #expect(event.string("why") == "This step needs approval under the current Hands rules.")
        try await bar.settle()
        let asking = try #require(bar.snapshots.first { $0.state == .asking }?.asking)
        #expect(asking.progress == "2/2")
        #expect(asking.what == event.string("what"))
        #expect(asking.why == event.string("why"))
        // The hub schema takes both fields.
        #expect(throws: Never.self) { try HandsValidator.object("ExecutorEvent", event) }
    }

    // MARK: Honest effects

    @Test func syntheticInputIsSentUnlessSomethingReadableChanged() throws {
        let still = HandsObserved(focus: "AXGroup||canvas|Board", value: "", title: "Board", sheets: 0, windows: 2)
        #expect(HandsObserved.effect(before: still, after: still) == "sent")
        #expect(HandsObserved.effect(before: nil, after: still) == "sent")
        var typed = still
        typed.value = "5:hello:hello"
        #expect(HandsObserved.effect(before: still, after: typed) == "confirmed")
        var sheet = still
        sheet.sheets = 1
        #expect(HandsObserved.effect(before: still, after: sheet) == "confirmed")
        // A read that failed (the app did not answer) is never a change: neither the window count nor focus.
        var unanswered = still
        unanswered.windows = nil
        unanswered.focus = nil
        unanswered.value = nil
        unanswered.title = nil
        unanswered.sheets = nil
        #expect(HandsObserved.effect(before: still, after: unanswered) == "sent")
        #expect(HandsObserved.effect(before: unanswered, after: still) == "sent")
        // "sent" is part of the protocol on both hubs, and the tools say what it means.
        _ = try HandsValidator.object("StepResult", ["i": 1, "status": "ok", "effect": "sent"] as JSONObject)
        #expect(HandsSchema.toolsJSON.contains("\\\"sent\\\" means real pointer or key input went out"))
        // The executor never reads an AXObserver notification as proof for synthetic input any more.
        let source = try String(contentsOf: DevApp.root.appendingPathComponent("Sources/FoveoKit/Hands/HandsMacExecutor.swift"), encoding: .utf8)
        #expect(!source.contains("settle.changed ? \"confirmed\" : \"unverified\", interrupted"))
    }

    // MARK: Window pictures

    @Test func imageIsOptInAndTakesTrue() throws {
        #expect(HandsShot.Request(nil) == nil)
        #expect(HandsShot.Request(false) == nil)
        #expect(HandsShot.Request("none") == nil)
        #expect(HandsShot.Request(true) == .window)
        #expect(HandsShot.Request("window") == .window)
        #expect(HandsShot.Request(["crop": "g3:e4"] as JSONObject) == .crop("g3:e4"))
        // Both hubs accept true and false, and default to none.
        let look = try HandsValidator.object("LookInput", ["image": true] as JSONObject)
        #expect(look["image"] as? Bool == true)
        #expect(try HandsValidator.object("LookInput", JSONObject()).string("image") == "none")
        #expect(throws: HandsValidator.Failure.self) { try HandsValidator.object("LookInput", ["image": "screen"] as JSONObject) }
    }

    @Test func picturesAreTheWindowSizedForAModel() {
        let window = CGRect(x: 100, y: 50, width: 3000, height: 1000)
        #expect(HandsShot.area(window: window, crop: nil) == window)
        // A crop keeps a margin and never leaves the window.
        #expect(HandsShot.area(window: window, crop: CGRect(x: 110, y: 60, width: 40, height: 20)) == CGRect(x: 100, y: 50, width: 74, height: 54))
        #expect(HandsShot.area(window: window, crop: CGRect(x: 9000, y: 9000, width: 10, height: 10)) == nil)
        #expect(HandsShot.scale(area: window.size, display: 2) * 3000 <= HandsShot.maxSide + 0.001)
        #expect(HandsShot.scale(area: CGSize(width: 400, height: 300), display: 2) == 2)
        // A mask lands where the field is, flipped into Core Graphics' bottom-left pixels.
        let mask = HandsShot.pixels(CGRect(x: 150, y: 70, width: 100, height: 20), area: CGRect(x: 100, y: 50, width: 400, height: 300), scale: CGSize(width: 2, height: 2), height: 600)
        #expect(mask == CGRect(x: 96, y: 600 - 84, width: 208, height: 48))
    }

    @Test func passwordFieldsAreBlackedOutBeforeEncoding() throws {
        let width = 400, height = 200
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(context.makeImage())
        let mask = CGRect(x: 100, y: 80, width: 120, height: 40)
        let (url, size) = try #require(HandsShot.encode(image, masks: [mask]))
        #expect(size == CGSize(width: width, height: height))
        #expect(url.hasPrefix("data:image/jpeg;base64,") && url.count <= HandsShot.maxLength)
        #expect(throws: Never.self) { try HandsValidator.object("LookResult", ["generation": 1, "binding": ["surface": "mac"], "outline": "x", "image": url] as JSONObject) }
        let data = try #require(Data(base64Encoded: String(url.dropFirst("data:image/jpeg;base64,".count))))
        let decoded = try #require(CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        // Inside the mask is black, outside stays white (bottom-left origin in the mask, top-left in the bitmap).
        #expect(try brightness(decoded, x: 160, y: height - 100) < 30)
        #expect(try brightness(decoded, x: 20, y: 20) > 220)
    }

    @Test func missingScreenRecordingSaysWhatToDo() {
        let note = HandsShot.Failure.screenRecording.note
        #expect(note.contains("Screen Recording") && note.contains("System Settings") && note.contains("look again"))
        for failure in [HandsShot.Failure.notOnScreen, .cropGone, .unchecked, .mostlyOffDisplay, .failed] {
            #expect(failure.note.hasPrefix("(No image: ") && !failure.note.contains("unsupported"), "\(failure)")
        }
    }

    private func brightness(_ image: CGImage, x: Int, y: Int) throws -> Int {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        let offset = (y * image.width + x) * 4
        return (Int(pixels[offset]) + Int(pixels[offset + 1]) + Int(pixels[offset + 2])) / 3
    }

    // MARK: Palettes, covering windows and the window list

    private func row(_ id: Int, pid: Int, app: String = "Freeform", title: String = "Board", layer: Int = 0,
                     bounds: CGRect = CGRect(x: 0, y: 0, width: 1200, height: 900)) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowOwnerName as String: app,
         kCGWindowName as String: title, kCGWindowLayer as String: layer, kCGWindowAlpha as String: 1.0,
         kCGWindowBounds as String: bounds.dictionaryRepresentation]
    }

    @Test func theAppsOwnPaletteIsNotSomethingCovering() {
        let me = pid_t(1)
        let rows = [
            row(31, pid: 8, title: "Window", bounds: CGRect(x: 500, y: 820, width: 300, height: 60)),
            row(32, pid: 8, title: "", layer: 3, bounds: CGRect(x: 0, y: 0, width: 200, height: 200)),
            row(20, pid: 8),
        ]
        let subroles: [CGWindowID: String] = [31: "AXFloatingWindow", 20: "AXStandardWindow"]
        let own = HandsWindows.companions(of: 20, pid: 8, rows: rows, subroles: subroles)
        #expect(own == [31, 32])
        let cover = { (point: CGPoint) in
            HandsWindows.cover(at: point, in: rows, me: me, window: 20, pid: 8, companions: own, security: { _ in false })
        }
        // Freeform's pen toolbar and a floating panel above it pass, the board shows through.
        #expect(cover(CGPoint(x: 600, y: 850)) == .clear)
        #expect(cover(CGPoint(x: 100, y: 100)) == .clear)
        // Another document window of the same app does cover it, and so does a dialog.
        let second = [row(40, pid: 8, title: "Other board", bounds: CGRect(x: 600, y: 300, width: 300, height: 300))] + rows
        let withDoc = HandsWindows.companions(of: 20, pid: 8, rows: second, subroles: subroles.merging([40: "AXStandardWindow"]) { a, _ in a })
        #expect(!withDoc.contains(40))
        guard case .covered(let blocker) = HandsWindows.cover(at: CGPoint(x: 700, y: 400), in: second, me: me, window: 20, pid: 8,
                                                              companions: withDoc, security: { _ in false }) else {
            Issue.record("a second board was not reported")
            return
        }
        #expect(blocker.id == 40 && blocker.title == "Other board")
        // Only a window known to be a companion is one. A window whose subrole could not be read, a window
        // Accessibility does not list that lies outside this one, and every window when the app's windows could
        // not be read at all, still cover it.
        let unknown = [row(41, pid: 8, title: "", bounds: CGRect(x: 600, y: 300, width: 300, height: 300)),
                       row(42, pid: 8, title: "", bounds: CGRect(x: 1100, y: 300, width: 300, height: 300))] + rows
        let strict = HandsWindows.companions(of: 20, pid: 8, rows: unknown, subroles: subroles.merging([41: ""]) { a, _ in a })
        #expect(!strict.contains(41) && !strict.contains(42) && strict.contains(31) && strict.contains(32))
        #expect(HandsWindows.companions(of: 20, pid: 8, rows: unknown, subroles: [:]).isEmpty)
        guard case .covered = HandsWindows.cover(at: CGPoint(x: 700, y: 400), in: unknown, me: me, window: 20, pid: 8,
                                                 companions: strict, security: { _ in false }) else {
            Issue.record("an unreadable window was taken for a palette")
            return
        }
    }

    @Test func aRealCoverIsNamedWithItsBounds() {
        let blocker = HandsWindows.Blocker(id: 7, pid: 9, app: "Notes", title: "Shopping", bounds: CGRect(x: 600, y: 300, width: 300, height: 300))
        let text = blocker.describe(over: CGRect(x: 0, y: 0, width: 1200, height: 600))
        #expect(text.contains("Notes \"Shopping\""))
        #expect(text.contains("x 600, y 300, 300×300 points on screen"))
        #expect(text.contains("x 0.50–0.75, y 0.50–1.00"), "\(text)")
        #expect(HandsWindows.Blocker(id: 7, pid: 9, app: "Safari", title: "", bounds: .zero).describe(over: .zero).hasPrefix("Safari covers"))
    }

    @Test func statusListsDocumentsNotPalettesOrPhantoms() {
        let board = HandsWindows.Info(id: 1, pid: 8, app: "Freeform", title: "Smiley", bounds: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let pens = HandsWindows.Info(id: 2, pid: 8, app: "Freeform", title: "Window", bounds: CGRect(x: 0, y: 0, width: 300, height: 60))
        let helper = HandsWindows.Info(id: 3, pid: 8, app: "Freeform", title: "", bounds: CGRect(x: 0, y: 0, width: 200, height: 200))
        let elsewhere = HandsWindows.Info(id: 4, pid: 8, app: "Freeform", title: "", bounds: .zero, onScreen: false)
        let lonely = HandsWindows.Info(id: 5, pid: 9, app: "Colors", title: "Colors", bounds: CGRect(x: 0, y: 0, width: 200, height: 300))
        #expect(HandsWindows.kind(board, subrole: .some("AXStandardWindow")) == .document)
        #expect(HandsWindows.kind(pens, subrole: .some("AXFloatingWindow")) == .palette)
        #expect(HandsWindows.kind(helper, subrole: .some(nil)) == .phantom)
        #expect(HandsWindows.kind(helper, subrole: nil) == .document)
        // A window on another Space cannot be asked: it stays, as before.
        #expect(HandsWindows.kind(elsewhere, subrole: .some(nil)) == .document)
        let kinds: [CGWindowID: HandsWindows.Kind] = [1: .document, 2: .palette, 3: .phantom, 5: .palette]
        // The palette and the phantom go while Freeform has a board to offer; an app with only a palette keeps it.
        #expect(HandsWindows.documents([board, pens, helper, elsewhere, lonely], kinds: kinds).map(\.id) == [1, 4, 5])
    }

    @Test func windowSizesAreInStatusAndLook() throws {
        _ = try HandsValidator.object("ControlTarget", ["id": "window:1", "surface": "mac", "width": 1440, "height": 900] as JSONObject)
        _ = try HandsValidator.object("LookResult", ["generation": 1, "binding": ["surface": "mac"], "outline": "x", "width": 1440, "height": 900] as JSONObject)
        #expect(throws: HandsValidator.Failure.self) { try HandsValidator.object("ControlTarget", ["id": "window:1", "surface": "mac", "width": -1] as JSONObject) }
    }

    // MARK: Refs that survive a rebuilt element

    private func node(_ pid: Int32, _ axRole: String, _ name: String, identifier: String = "") -> HandsNode {
        HandsNode(element: AXUIElementCreateApplication(pid), axRole: axRole, subrole: "", role: HandsAX.role(axRole, ""), name: name,
                  value: nil, enabled: true, focused: false, frame: CGRect(x: 0, y: 0, width: 10, height: 10), identifier: identifier,
                  children: [], titleElement: nil)
    }

    @Test func aRebuiltButtonIsFoundAgainByItsIdentity() throws {
        let refs = HandsRefs()
        refs.nextGeneration()
        let save = node(91_001, "AXButton", "Save")
        let rowA = node(91_002, "AXRow", "")
        let ref = refs.register(save)
        _ = refs.register(rowA)
        // The list renumbered and the app rebuilt every element: the old Save is gone, a new one has its identity.
        let rebuilt = node(91_003, "AXButton", "Save")
        var asked = 0
        let gone: (AXUIElement) -> HandsNode? = { _ in nil }
        let found = refs.resolve(ref, read: gone, relocate: { fingerprint in
            asked += 1
            return fingerprint == save.fingerprint ? [rebuilt] : []
        })
        #expect(try found.get().name == "Save")
        #expect(CFEqual(try found.get().element, rebuilt.element))
        // From then on the ref reads the new element directly.
        let live: (AXUIElement) -> HandsNode? = { CFEqual($0, rebuilt.element) ? rebuilt : nil }
        #expect((try? refs.resolve(ref, read: live).get()) != nil)
        #expect(asked == 1)
    }

    @Test func aRefNeverLandsOnSomethingElse() {
        let refs = HandsRefs()
        refs.nextGeneration()
        let delete = node(92_001, "AXButton", "Delete")
        let ref = refs.register(delete)
        // The same element now says something else (a reused row view): never returned as it is.
        let reused = node(92_001, "AXButton", "Archive")
        #expect((try? refs.resolve(ref, read: { _ in reused }).get()) == nil)
        // Two controls with that identity: ambiguous, so stale rather than a guess.
        #expect((try? refs.resolve(ref, read: { _ in nil }, relocate: { _ in [delete, delete] }).get()) == nil)
        // A control with no identifier and no name cannot be found again.
        let row = node(92_002, "AXRow", "")
        let rowRef = refs.register(row)
        var asked = false
        #expect((try? refs.resolve(rowRef, read: { _ in nil }, relocate: { _ in asked = true; return [row] }).get()) == nil)
        #expect(!asked)
        #expect(HandsRefs.identifiable("AXButton|||Save") && HandsRefs.identifiable("AXButton||save-button|"))
        #expect(!HandsRefs.identifiable("AXRow|||"))
        // Names that differ only late are two controls, not one.
        let long = String(repeating: "Quarterly revenue by region ", count: 4)
        #expect(node(92_003, "AXButton", long + "North").fingerprint != node(92_004, "AXButton", long + "South").fingerprint)
        // Refs older than the kept generations resolve only to the same control, unchanged; never to one that
        // says something else now.
        for _ in 0..<5 { refs.nextGeneration() }
        #expect((try? refs.resolve(ref, read: { _ in reused }).get()) == nil)
        #expect((try? refs.resolve(ref, read: { _ in delete }).get()) != nil)
    }

    @Test func resolvingAnOldRefNeverChangesWhatANewerOneNames() {
        let refs = HandsRefs()
        refs.nextGeneration()
        let element = node(93_001, "AXButton", "Save")
        let old = refs.register(element)
        // The next look sees the same element under another name.
        refs.nextGeneration()
        let archive = node(93_001, "AXButton", "Archive")
        let newer = refs.register(archive)
        // The old ref finds a rebuilt Save; the newer ref must still mean Archive, never that Save.
        let rebuilt = node(93_002, "AXButton", "Save")
        #expect((try? refs.resolve(old, read: { _ in archive }, relocate: { _ in [rebuilt] }).get()) != nil)
        let read: (AXUIElement) -> HandsNode? = { CFEqual($0, rebuilt.element) ? rebuilt : archive }
        #expect((try? refs.resolve(newer, read: read, relocate: { _ in [] }).get()) == nil)
    }

    @Test func askingDetailsFitTheSchemaInUTF16() throws {
        let family = "👨‍👩‍👧‍👦"
        let text = "Send " + String(repeating: family, count: 30)
        let capped = HandsAX.cap(text)
        #expect(capped.utf16.count <= 200 && text.hasPrefix(capped) && capped.count > 5)
        #expect(HandsAX.cap("Send now") == "Send now")
        _ = try HandsValidator.object("ExecutorEvent", ["kind": "step.asking", "plan_id": "p", "step": 1, "what": capped, "why": capped] as JSONObject)
    }

    // MARK: Names for icon-only buttons

    @Test func iconButtonsAreNamedFromTheirTooltipOrSubrole() {
        func label(title: String? = nil, description: String? = nil, help: String? = nil, axRole: String = "AXButton", subrole: String = "") -> String {
            HandsAX.label(title: title, description: description, titleText: nil, value: nil, placeholder: nil, help: help, axRole: axRole, subrole: subrole)
        }
        #expect(label(title: "Save", help: "Save the board") == "Save")
        #expect(label(description: "Share", help: "Share this board") == "Share")
        #expect(label(title: "  ", help: "Insert a sticky note") == "Insert a sticky note")
        #expect(label(subrole: "AXCloseButton") == "Close")
        #expect(label(subrole: "AXMinimizeButton") == "Minimize")
        #expect(label(subrole: "AXZoomButton") == "Zoom")
        #expect(label(subrole: "AXFullScreenButton") == "Full Screen")
        #expect(label() == "")
        // Text keeps its own value, and a field its placeholder, before any tooltip.
        #expect(HandsAX.label(title: nil, description: nil, titleText: nil, value: "Hello", placeholder: nil, help: "tip", axRole: "AXStaticText", subrole: "") == "Hello")
        #expect(HandsAX.label(title: nil, description: nil, titleText: nil, value: "typed", placeholder: "Search", help: "tip", axRole: "AXTextField", subrole: "") == "Search")
    }

    // MARK: One bar for the session

    @Test(.timeLimit(.minutes(1))) func twoPlansInARowKeepOneBar() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let bar = RecordingBar()
        executor.session = bar.session
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        for id in ["p_one", "p_two"] {
            executor.receive(Self.onMac(id, [["do": "wait", "ms": 1]]))
            let result = try await sink.next()
            #expect(result.string("status") == "done")
        }
        try await bar.settle()
        let states = bar.snapshots.map(\.state)
        // Acting, then thinking between plans: never off or ended, so the bar never flashes away.
        #expect(states.contains(.acting) && states.last == .thinking, "\(states)")
        #expect(!states.contains(.off) && !states.contains(.ended))
        #expect(bar.snapshots.last?.detail == "Finished: Draw")
        #expect(bar.snapshots.last?.title == "Your agent is working with Foveo")
    }

    @Test(.timeLimit(.minutes(1))) func pauseNewPlansHoldsTheNextOne() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let bar = RecordingBar()
        executor.session = bar.session
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        executor.holdNewPlans(true)
        executor.receive(Self.onMac("p_held", [["do": "wait", "ms": 1]]))
        try await bar.until { $0.state == .paused }
        #expect(bar.session.snapshot.pausedByYou)
        executor.receive(["id": "cleanup", "kind": "session", "op": "end", "tidy": "hide"])
        #expect(try await sink.next().string("state") == "paused")
        #expect(bar.session.snapshot.state == .paused && executor.isBusy)
        executor.resumePressed()
        let result = try await sink.next()
        #expect(result.string("status") == "done")
        #expect(executor.holdNext.value == 0)
        try await bar.settle()
        #expect(!bar.session.snapshot.holdNewPlans)
    }

    @Test(.timeLimit(.minutes(1))) func aStepUnderWayAtEndNeverBringsTheBarBack() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let bar = RecordingBar()
        executor.session = bar.session
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        bar.session.report(.touch(agent: nil))
        executor.endSoon(by: .person)
        try await bar.until { $0.state == .ended }
        // A step that began before the End reports late: the bar stays ended.
        executor.report(.acting(HandsActing(intent: "Draw", step: "Late step", progress: nil, target: nil), agent: nil))
        try await bar.settle()
        #expect(bar.session.snapshot.state == .ended)
        #expect(!bar.snapshots.drop { $0.state != .ended }.contains { $0.state == .acting })
        // A plan that reaches the Mac after it (the hub admitted it) shows at once, its question included.
        sink.onEvent = { event in
            if event.string("kind") == "decision.request" {
                executor.receive(["id": "d1", "kind": "decide", "plan_id": "p_after", "step": 1, "decision": "ask_human"])
            }
        }
        executor.receive(Self.onMac("p_after", [["do": "wait", "ms": 1]], ask: [1]))
        try await bar.until { $0.state == .asking }
        executor.answerPressed("allow")
        #expect(try await sink.next().string("status") == "done")
        try await bar.until { $0.state == .thinking }
    }

    @Test(.timeLimit(.minutes(1))) func appConsentMatchesThePreviewAndExpires() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        executor.opener.find = { _ in .init(url: URL(fileURLWithPath: "/sample"), bundle: "com.apple.Terminal", name: "Terminal") }
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        var run = Self.onMac("p_terminal", [["do": "open", "app": "Terminal"]])
        // Promptless preview omits routine built-in app_approval prompts.
        executor.receive(["kind": "preview", "id": "preview-promptless", "trust_mode": "promptless", "plan": run["plan"]!])
        let promptlessPreview = try await sink.next()
        #expect((promptlessPreview["steps"] as? [JSONObject])?.first?["app_approval"] == nil)
        // Confirm risky / strict asks once per session and matches preview.
        run["trust_mode"] = "confirm_risky"
        let preview: JSONObject = ["kind": "preview", "id": "preview", "trust_mode": "confirm_risky", "plan": run["plan"]!]
        executor.receive(preview)
        let checked = try await sink.next()
        let why = try #require((checked["steps"] as? [JSONObject])?.first?["app_approval"] as? String)
        let bar = RecordingBar()
        executor.session = bar.session
        executor.receive(run)
        try await bar.until { $0.state == .asking }
        #expect(bar.session.snapshot.asking?.why == why)
        #expect(bar.session.snapshot.asking?.what.contains("this session") == true)
        executor.answerPressed("allow")
        _ = try await sink.next()
        executor.receive(preview)
        let allowed = try await sink.next()
        #expect((allowed["steps"] as? [JSONObject])?.first?["app_approval"] == nil)
        executor.receive(["id": "clean", "kind": "session", "op": "end"])
        #expect(try await sink.next().string("state") == "ended")
        executor.receive(preview)
        let fresh = try await sink.next()
        #expect((fresh["steps"] as? [JSONObject])?.first?["app_approval"] as? String == why)
    }

    // MARK: Helpers

    static func onMac(_ id: String, _ steps: [JSONObject], ask: [Int] = []) -> JSONObject {
        ["id": "c_\(id)", "kind": "run", "plan_id": id, "approval": "builtin", "ask": ask,
         "plan": ["target": "mac", "intent": "Draw", "finish": "none", "steps": steps] as JSONObject]
    }
}

/// Records what the session bar was asked to show, without a window.
@MainActor
final class RecordingBar: HandsSessionPresenting {
    let session = HandsSession()
    private(set) var snapshots = [HandsSessionSnapshot]()
    private(set) var dodges = [[CGRect]]()
    var frame: CGRect?

    init() { session.presenter = self }

    func render(_ snapshot: HandsSessionSnapshot) { snapshots.append(snapshot) }
    func dodge(_ keepOut: [CGRect]) -> CGRect? {
        dodges.append(keepOut)
        return frame
    }
    var pillFrame: CGRect? { frame }

    /// Lets the executor's main-queue updates land.
    func settle() async throws {
        for _ in 0..<5 { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    func until(_ check: (HandsSessionSnapshot) -> Bool) async throws {
        for _ in 0..<200 where !check(session.snapshot) { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(check(session.snapshot), "\(session.snapshot.state)")
    }
}
