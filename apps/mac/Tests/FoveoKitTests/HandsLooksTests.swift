import AppKit
import Testing
@testable import FoveoKit

/// What an agent reads and names on the Mac: text read the way a person reads it, the match modes, compact
/// looks without noise, refs that outlive their look, what a missing target was near, which apps build their
/// page accessibility only when asked, and how a look's picture maps onto its window. Everything here is
/// silent: no window, no pointer moves, no capture. The same paths on real windows run in the lab host
/// (`HandsTests.macHandsLookQualityOnARealWindow`, on CI or with FOVEO_VISIBLE_TESTS=1).
@MainActor
struct HandsLooksTests {
    init() { Outside.makeInert() }

    private func node(_ axRole: String, _ name: String, value: Any? = nil, subrole: String = "", identifier: String = "") -> HandsNode {
        HandsNode(element: AXUIElementCreateApplication(95_001), axRole: axRole, subrole: subrole, role: HandsAX.role(axRole, subrole), name: name,
                  value: value, enabled: true, focused: false, frame: CGRect(x: 0, y: 0, width: 10, height: 10), identifier: identifier,
                  children: [], titleElement: nil)
    }

    // MARK: Text as a person reads it

    @Test func normalizingDropsInvisibleMarksAndKeepsLines() {
        // Direction marks and zero-width characters vanish; a no-break or thin space is a space.
        #expect(HandsText.normalize("\u{200E}Total\u{00A0}\u{2009} due\u{200B}\u{FEFF}") == "total due")
        #expect(HandsText.normalize("\u{202B}Save\u{202C}") == "save")
        // NFKC: full-width letters and ligatures read as plain ones.
        #expect(HandsText.normalize("Ｓａｖｅ ﬁle") == "save file")
        // Spaces collapse within a line, never across one.
        #expect(HandsText.normalized("first   line  \r\n  second\tline") == "first line\nsecond line")
    }

    @Test func numberModeReadsGroupedDigitsAlike() {
        #expect(HandsText.matches("4,857", "4857", mode: .number))
        #expect(HandsText.matches("Total: 4\u{202F}857.00", "4,857", mode: .number))
        #expect(HandsText.matches("4'857", "4857", mode: .number))
        #expect(!HandsText.matches("48,57", "4857", mode: .number))
        #expect(!HandsText.matches("14,857", "4857", mode: .number))
        // 3,5 is three and a half, never 35 (Foveo for Chrome reads it the same way).
        #expect(!HandsText.matches("35", "3,5", mode: .number))
        #expect(HandsText.matches("3.5", "3,5", mode: .number))
        #expect(HandsText.numbers("3,5 and -1,200.50") == ["3.5", "-1200.5"])
    }

    @Test func runawayRegexesAreRefusedAndModesDecideNames() throws {
        #expect(HandsText.regex("^(a+)+$") == nil)
        #expect(HandsText.regex("(a|aa)*b") == nil)
        // Extra parentheses hide nothing; plain and named groups stay usable, look-arounds and inline flags do not.
        #expect(HandsText.regex("^((a+))+$") == nil)
        #expect(HandsText.regex("^(?:(a*)b)*$") == nil)
        #expect(HandsText.regex("(?:total|sum)") != nil)
        #expect(HandsText.regex(#"(?:abc)+ \d{2}"#) != nil)
        #expect(HandsText.regex(#"(?<word>\w+) [(+]"#) != nil)
        #expect(HandsText.regex(#"(?=x)x"#) == nil)
        #expect(HandsText.regex(#"(?<!a)b"#) == nil)
        #expect(HandsText.regex("(?i)a") == nil)
        #expect(HandsText.regex(#"(\w)\1"#) == nil)
        #expect(HandsText.regex("[") == nil)
        #expect(HandsText.regex(#"invoice \d+"#) != nil)
        #expect(!HandsText.matches(String(repeating: "a", count: 30) + "!", "^(a+)+$", mode: .regex))
        // An invalid pattern can match nothing, so it can prove nothing gone.
        #expect(HandsTargets.grader(["text": "[", "match": "regex"]) == nil)
        #expect(HandsMacExecutor.presence(["text": "[", "match": "regex"]) == nil)
        // A number target never matches a name with no number in it, equal or not.
        let total = try #require(HandsTargets.grader(["role": "button", "name": "Total", "match": "number"]))
        #expect(total(node("AXButton", "Total")) == nil)
        let four = try #require(HandsTargets.grader(["role": "button", "name": "4857", "match": "number"]))
        #expect(four(node("AXButton", "Pay 4,857")) == .partial)
    }

    @Test func typingOverThePlansOwnSelectionIsNotRemovedText() {
        let before = HandsObserved(focus: "f", valueCount: 13, focusRole: "textbox")
        // "Draft subject", "Draft" selected by the plan, then "x": 9 characters.
        let after = HandsObserved(focus: "f", valueCount: 9, focusRole: "textbox")
        #expect(HandsObserved.removedText(before: before, after: after, key: "x"))
        #expect(!HandsObserved.removedText(before: before, after: after, key: "x", replacing: 5))
        // More gone than was selected: still removed text.
        let shorter = HandsObserved(focus: "f", valueCount: 4, focusRole: "textbox")
        #expect(HandsObserved.removedText(before: before, after: shorter, key: "x", replacing: 5))
        // Counted in UTF-16 units, as the selection is: "😀abcde" (7) with the emoji selected (2), then "x".
        let emoji = HandsObserved(focus: "f", valueCount: "😀abcde".utf16.count, focusRole: "textbox")
        #expect(!HandsObserved.removedText(before: emoji, after: HandsObserved(focus: "f", valueCount: "xabcde".utf16.count, focusRole: "textbox"),
                                           key: "x", replacing: 2))
        #expect(HandsObserved.removedText(before: emoji, after: HandsObserved(focus: "f", valueCount: "xbcde".utf16.count, focusRole: "textbox"),
                                          key: "x", replacing: 2))
    }

    @Test func aRegexThatCannotReadAllTheTextDecidesNothing() {
        let long = String(repeating: "a", count: 20_000) + "needle"
        // Too long to search: neither found nor proven absent, and never a made-up end for $.
        #expect(HandsText.regexSearch(long, "needle$") == nil)
        #expect(HandsText.regexSearch(String(repeating: "a", count: 20_001), "^a+$") == nil)
        #expect(!HandsText.matches(long, "needle$", mode: .regex))
        #expect(HandsText.regexSearch("short needle", "needle$") == true)
        #expect(HandsText.regexSearch("short", "needle") == false)
        // A control the search could not decide keeps a regex target from being called gone.
        let field = node("AXTextField", "", value: long)
        let target: JSONObject = ["role": "textbox", "value": "needle$", "match": "regex"]
        #expect(HandsMacExecutor.presence(target)?(field) == false)
        #expect(HandsTargets.undecided(target)?(field) == true)
        #expect(HandsTargets.undecided(target)?(node("AXTextField", "", value: "short")) == false)
        // A second search that finds what the first (timed out) did not: still never proof of gone.
        #expect(HandsTargets.undecided(target)?(node("AXTextField", "", value: "a needle")) == true)
        #expect(HandsTargets.undecided(["role": "textbox", "value": "x"]) == nil)
        // An octal escape reads like a back-reference: refused.
        #expect(HandsText.regex(#"\012"#) == nil)
    }

    @Test func theOtherModesCompareWhatTheyShould() {
        #expect(HandsText.matches("Save As…", "save", mode: .contains))
        #expect(!HandsText.matches("Save As…", "save", mode: .exact))
        #expect(HandsText.matches("  SAVE ", "save", mode: .exact))
        #expect(HandsText.matches("Invoice 2026-12", #"invoice \d{4}-\d{2}"#, mode: .regex))
        #expect(!HandsText.matches("anything", String(repeating: "a", count: 201), mode: .regex))
        // A name either way round, but never a single letter inside the wanted words.
        #expect(HandsText.matches("Save", "Save draft", mode: .contains, either: true))
        #expect(!HandsText.matches("S", "Save draft", mode: .contains, either: true))
        // An empty value check means an empty field.
        #expect(HandsText.matches("", "", mode: .contains))
        #expect(!HandsText.matches("x", "", mode: .contains))
    }

    @Test func targetsMatchByModeAndByValue() throws {
        let total = node("AXStaticText", "4,857")
        let byNumber = try #require(HandsTargets.grader(["text": "4857", "match": "number"]))
        #expect(byNumber(total) != nil)
        let plain = try #require(HandsTargets.grader(["text": "4857"]))
        #expect(plain(total) == nil)
        // An unnamed field by the value it holds; a secure field never by its value.
        let field = node("AXTextField", "", value: "Draft subject")
        let value = try #require(HandsTargets.grader(["role": "textbox", "value": "draft"]))
        #expect(value(field) == .partial)
        let whole = try #require(HandsTargets.grader(["role": "textbox", "value": "Draft subject"]))
        #expect(whole(field) == .exact)
        #expect(value(node("AXTextField", "", value: "draft", subrole: "AXSecureTextField")) == nil)
        // An exact name beats a partial one.
        let save = try #require(HandsTargets.grader(["role": "button", "name": "Save"]))
        #expect(save(node("AXButton", "Save")) == .exact)
        #expect(save(node("AXButton", "Save As…")) == .partial)
        #expect(HandsTargets.grader(["role": "button", "name": " "]) == nil)
    }

    @Test func multiLineValuesShowTheirBreaks() {
        #expect(HandsAX.cutLines("Dear Sam,\n\nThanks   again", 200).text == #"Dear Sam,\n\nThanks again"#)
        #expect(HandsAX.cutLines("one\ntwo", 5) == ("one…", true))
    }

    @Test func unnamedFieldsAreNamedByWhatTheAppSays() {
        let label = { (identifier: String, description: String?) in
            HandsAX.label(title: nil, description: nil, titleText: nil, value: "", placeholder: nil, help: nil, axRole: "AXTextField",
                          subrole: "", identifier: identifier, roleDescription: description)
        }
        #expect(label("recipientField", nil) == "recipientField")
        #expect(label("_NS:123", "address and search bar") == "address and search bar")
        #expect(label("", "text field") == "")
        #expect(label("6F9619FF-8B86-D011-B42D-00C04FC964FF", nil) == "")
    }

    // MARK: Compact looks without noise

    @Test func unnamedControlsThatSayNothingAreLeftOut() {
        let drop = { (role: String, name: String, value: String?, namedBelow: Bool, sidebar: Bool) in
            HandsLookNoise.dropped(role: role, name: name, value: value, focused: false, checked: nil, secure: false,
                                   namedBelow: namedBelow, inSidebar: sidebar)
        }
        #expect(drop("button", "", nil, false, false))
        #expect(!drop("button", "", nil, true, false))
        #expect(!drop("button", "Save", nil, false, false))
        #expect(!drop("slider", "", "40", false, false))
        // Where text goes stays, and so do rows (they fold instead).
        #expect(!drop("textbox", "", nil, false, false))
        #expect(!drop("row", "", nil, false, false))
        // Unnamed color wells, and unnamed color tags in a sidebar.
        #expect(drop("colorwell", "", "rgb", false, false))
        #expect(drop("row", "", nil, false, true))
        #expect(!drop("row", "Red", nil, false, true))
        #expect(!HandsLookNoise.dropped(role: "checkbox", name: "", value: nil, focused: false, checked: true, secure: false, namedBelow: false, inSidebar: false))
        #expect(!HandsLookNoise.dropped(role: "button", name: "", value: nil, focused: true, checked: nil, secure: false, namedBelow: false, inSidebar: false))
    }

    @Test func runsOfIdenticalLinesFold() {
        let rows = (1...23).map { "    row [g4:e\($0 + 10)]" }
        let lines = ["  table \"Orders\" [g4:e10]"] + rows + ["  button \"Add\" [g4:e40]", "  button \"Add\" [g4:e41]"]
        #expect(HandsLookNoise.collapseRuns(lines) == [
            "  table \"Orders\" [g4:e10]", "    row ×23 (unnamed) [g4:e11]", "  button \"Add\" [g4:e40]", "  button \"Add\" [g4:e41]",
        ])
        let named = ["  button \"Delete\" disabled [g4:e1]", "  button \"Delete\" disabled [g4:e2]", "  button \"Delete\" disabled [g4:e3]"]
        #expect(HandsLookNoise.collapseRuns(named) == ["  button \"Delete\" ×3 disabled [g4:e1]"])
    }

    // MARK: Refs that outlive their look, and what a missing target was near

    @Test func aRefFromALookLetGoStillNamesTheSameControl() {
        let refs = HandsRefs()
        refs.nextGeneration()
        let clear = node("AXButton", "Clear")
        let ref = refs.register(clear)
        for _ in 0..<6 { refs.nextGeneration() }
        var now: String?
        #expect((try? refs.resolve(ref, read: { _ in clear }, rebound: { now = $0 }).get()) != nil)
        #expect(now == "g7:e1")
        #expect(HandsRefs.number("g7:e1") == 1)
        #expect(HandsRefs.number("g3:f2:e14") == 14)
        // The ref now resolves as itself without rebinding again.
        var again: String?
        #expect((try? refs.resolve("g7:e1", read: { _ in clear }, rebound: { again = $0 }).get()) != nil)
        #expect(again == nil)
        // A control renamed since: stale, and what it is now can still be read.
        #expect(refs.current(ref, read: { _ in self.node("AXButton", "Clear all") })?.name == "Clear all")
    }

    @Test func anOldRefAnswersToWhatItsOwnLookSaw() {
        let refs = HandsRefs()
        refs.nextGeneration()
        let element = AXUIElementCreateApplication(95_002)
        let named = { (name: String) in
            HandsNode(element: element, axRole: "AXButton", subrole: "", role: "button", name: name, value: nil, enabled: true, focused: false,
                      frame: nil, identifier: "", children: [], titleElement: nil)
        }
        let first = refs.register(named("Clear"))
        // A later look lists the same element under a new name.
        refs.nextGeneration()
        _ = refs.register(named("Clear all"))
        for _ in 0..<6 { refs.nextGeneration() }
        // The first look's ref named "Clear": the control now says "Clear all", so that ref is stale.
        #expect((try? refs.resolve(first, read: { _ in named("Clear all") }).get()) == nil)
        // Returning to the original name cannot undo an intervening change.
        guard case .failure(.staleRef) = refs.resolve(first, read: { _ in named("Clear") }) else {
            Issue.record("A ref with a changed identity was revived")
            return
        }
        // Far older than any look kept: stale whatever it says.
        for _ in 0..<70 { refs.nextGeneration() }
        #expect((try? refs.resolve(first, read: { _ in named("Clear") }).get()) == nil)
    }

    @Test func anOldRefNeverRewritesWhatTheCurrentLookRecorded() {
        let refs = HandsRefs()
        refs.nextGeneration()
        let element = AXUIElementCreateApplication(95_003)
        let named = { (name: String) in
            HandsNode(element: element, axRole: "AXButton", subrole: "", role: "button", name: name, value: nil, enabled: true, focused: false,
                      frame: nil, identifier: "", children: [], titleElement: nil)
        }
        let first = refs.register(named("Clear"))
        for _ in 0..<5 { refs.nextGeneration() }
        // The current look lists the same element as "Clear all".
        let current = refs.register(named("Clear all"))
        // It says "Clear" again: the old ref is stale (the current look has its own record), and the current
        // ref still answers to "Clear all".
        #expect((try? refs.resolve(first, read: { _ in named("Clear") }).get()) == nil)
        #expect((try? refs.resolve(current, read: { _ in named("Clear") }).get()) == nil)
        #expect((try? refs.resolve(current, read: { _ in named("Clear all") }).get()) != nil)
    }

    @Test func nearRanksMenusFirstThenCloseNames() {
        let rank = { (name: String, role: String, onTop: Bool) in
            HandsTargets.nearRank(wantRole: "button", want: "Save", role: role, name: name, onTop: onTop)
        }
        // The wanted name under another role, a name around it, a typo, then the same role under another name.
        #expect(rank("Save", "menuitem", false) == 10)
        #expect(rank("Save draft", "button", false) == 11)
        #expect(rank("Sve", "button", false) == 12)
        #expect(rank("Cancel", "button", false) == 13)
        #expect(rank("Cancel", "link", false) == nil)
        #expect(rank("Save", "button", false) == nil)
        // An open menu or sheet comes first, whatever the name.
        #expect(rank("Cancel", "button", true)! < rank("Save", "menuitem", false)!)
        #expect(HandsTargets.wanted(["role": "button", "name": "Save"]) as? [String: String] == ["role": "button", "name": "Save"])
        #expect(HandsTargets.wanted(["ref": "g1:e1"]) == nil)
    }

    // MARK: Retries and replays

    @Test func aRetryHashIgnoresHowTheResultIsReported() {
        let base: JSONObject = ["target": "window:1", "intent": "Save", "steps": [["do": "press", "target": ["ref": "g1:e1"]]]]
        var other = base
        other["finish"] = "look"
        other["failure_context"] = "full"
        #expect(HandsRules.requestBodyHash(base) == HandsRules.requestBodyHash(other))
        other["intent"] = "Save it"
        #expect(HandsRules.requestBodyHash(base) != HandsRules.requestBodyHash(other))
    }

    // MARK: Apps that build their page accessibility only when asked

    @Test func chromiumShellsAreToldByWhatTheyShip() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("hands-chromium-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let make = { (path: String) in try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true) }
        try make("Electron.app/Contents/Frameworks/Electron Framework.framework")
        try make("Browser.app/Contents/Frameworks/Browser Framework.framework/Versions/131.0.1/Helpers/Browser Helper (Renderer).app")
        try make("Plain.app/Contents/Frameworks/Sparkle.framework/Versions/B")
        try make("Bare.app/Contents/MacOS")
        #expect(HandsMacExecutor.isChromiumShell(root.appendingPathComponent("Electron.app")))
        #expect(HandsMacExecutor.isChromiumShell(root.appendingPathComponent("Browser.app")))
        #expect(!HandsMacExecutor.isChromiumShell(root.appendingPathComponent("Plain.app")))
        #expect(!HandsMacExecutor.isChromiumShell(root.appendingPathComponent("Bare.app")))
    }

    // MARK: Selecting text, and a look's picture

    @Test func selectTextFindsTheOccurrenceAsked() {
        let value = "Boxes of boxes: BOXES"
        #expect(HandsMacExecutor.occurrence(of: "boxes", in: value, 1) == NSRange(location: 0, length: 5))
        #expect(HandsMacExecutor.occurrence(of: "boxes", in: value, 3) == NSRange(location: 16, length: 5))
        #expect(HandsMacExecutor.occurrence(of: "boxes", in: value, 4) == nil)
        // UTF-16 offsets, as AXSelectedTextRange counts them.
        #expect(HandsMacExecutor.occurrence(of: "b", in: "👋 b", 1) == NSRange(location: 3, length: 1))
    }

    @Test func aPictureOfAWindowPartlyOffItsDisplayIsClipped() throws {
        let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
        // 30% off the right edge: the visible part is captured.
        let window = CGRect(x: 1512 - 700, y: 100, width: 1000, height: 600)
        let shown = try #require(HandsShot.visible(area: window, window: window, display: display))
        #expect(shown == CGRect(x: 812, y: 100, width: 700, height: 600))
        // Less than half on the display: no picture.
        #expect(HandsShot.visible(area: window.offsetBy(dx: 400, dy: 0), window: window.offsetBy(dx: 400, dy: 0), display: display) == nil)
        #expect(HandsShot.mainDisplay(of: window, among: [CGRect(x: 1512, y: 0, width: 1920, height: 1080), display]) == display)
        // An image point maps back onto the window: visible origin plus pixels over scale.
        let map = HandsShot.ImageMap(generation: 3, visible: CGRect(x: 0, y: 0, width: 700, height: 600), pixels: CGSize(width: 1400, height: 1200), clipped: true)
        #expect(map.point(700, 300) == CGPoint(x: 350, y: 150))
        #expect(map.point(1401, 10) == nil)
        #expect(map.scale == 2)
        let wide = HandsShot.ImageMap(generation: 3, visible: CGRect(x: 0, y: 0, width: 2000, height: 1000), pixels: CGSize(width: 1568, height: 784), clipped: false)
        let corner = try #require(wide.point(1568, 784))
        #expect(abs(corner.x - 2000) < 0.01 && abs(corner.y - 1000) < 0.01)
        // A narrow crop rounds its width far from exact: each axis maps on its own.
        let narrow = HandsShot.ImageMap(generation: 3, visible: CGRect(x: 10, y: 0, width: 2, height: 900), pixels: CGSize(width: 3, height: 1568), clipped: true)
        let low = try #require(narrow.point(1, 1000))
        #expect(abs(low.y - 574.0) < 1)
        #expect(narrow.point(1, 1500) != nil)
    }

    @Test func aPauseNearTheEndOfACheckIsNeverItsAnswer() {
        let gate = HandsGate()
        gate.begin()
        let observe = { let now = gate.observe(); return (running: now.state == .running, pauses: now.pauses) }
        // Paused during the last sleep, with the budget gone by the time it wakes: interrupted, not failed.
        let late = HandsMacExecutor.poll(within: 0.05, observe: observe,
                                         sleep: { _ = gate.pauseByYou(.click); Thread.sleep(forTimeInterval: $0) }) { "still false" }
        #expect(late.failed == "still false" && late.interrupted)
        _ = gate.resume()
        // Paused and Resumed during the last sleep, by you or by the agent: running again when it wakes, still
        // interrupted.
        for pause in [{ gate.pauseByYou(.click) }, { gate.pauseByAgent() }] {
            let both = HandsMacExecutor.poll(within: 0.05, observe: observe,
                                             sleep: { _ = pause(); _ = gate.resume(); Thread.sleep(forTimeInterval: $0) }) { "still false" }
            #expect(both.interrupted && gate.isRunning)
        }
        // Paused and Resumed between two readings, before a look at the gate: the count already moved.
        var readings = 0
        let between = HandsMacExecutor.poll(within: 1, observe: observe) {
            readings += 1
            if readings == 1 { _ = gate.pauseByYou(.click); _ = gate.resume() }
            return "still false"
        }
        #expect(between.interrupted && readings == 1)
        // A Pause and a Resume each move the count with the state, in one step; a refused one moves nothing.
        let start = gate.observe()
        #expect(gate.pauseByAgent() && gate.observe() == (.pausedByAgent, start.pauses + 1))
        #expect(!gate.pauseByYou(.click) && gate.observe().pauses == start.pauses + 1)
        #expect(gate.resume() && gate.observe() == (.running, start.pauses + 2))
        // Paused for one reading, resumed before the caller looks: the pause is still reported.
        var stub = 0
        let raced = HandsMacExecutor.poll(within: 1, observe: { (running: stub != 1, pauses: 0) }) { stub += 1; return "still false" }
        #expect(raced.interrupted && stub == 1)
        // Nothing in between: a false check is its answer once the budget runs out, and a true one ends at once.
        let calm = HandsMacExecutor.poll(within: 0.05, observe: observe) { "still false" }
        #expect(calm.failed == "still false" && !calm.interrupted)
        #expect(HandsMacExecutor.poll(within: 1, observe: observe) { nil } == (nil, false))
        // A Stop is never undone by a Pause or Resume.
        gate.stop(byYou: true, .pill)
        #expect(!gate.pauseByYou(.click) && !gate.resume() && gate.isStopped)
    }

    @Test func aPointerStepKeepsTheImageMapItWasClassifiedWith() {
        let early = HandsShot.ImageMap(generation: 1, visible: CGRect(x: 0, y: 0, width: 700, height: 600), pixels: CGSize(width: 1400, height: 1200), clipped: false)
        let late = HandsShot.ImageMap(generation: 2, visible: CGRect(x: 0, y: 0, width: 700, height: 600), pixels: CGSize(width: 700, height: 600), clipped: false)
        // No picture when classified, one taken mid-step: the step still has none, so a space image point stops.
        #expect(HandsMacExecutor.imageMap(captured: .some(nil), latest: late) == nil)
        // A picture when classified: a later look does not change where the point lands.
        #expect(HandsMacExecutor.imageMap(captured: .some(early), latest: late)?.generation == 1)
        // Outside a pointer step: the latest look's.
        #expect(HandsMacExecutor.imageMap(captured: nil, latest: late)?.generation == 2)
    }
}
