import AppKit
import Carbon
import Testing
@testable import FoveoKit

/// Full desktop for Hands: open, click_at, drag, stroke and windows on every Space. Everything here is
/// silent: no window, no app opens, and the pointer never moves (gestures post into a recorder).
struct HandsDesktopTests {
    // MARK: Schema, the same on both hubs

    private func run(_ steps: [JSONObject], _ extra: JSONObject = [:]) throws -> JSONObject {
        var body: JSONObject = ["intent": "Draw", "steps": steps]
        for (key, value) in extra { body[key] = value }
        return try HandsValidator.object("RunInput", body)
    }

    @Test func desktopVerbsParseWithTheirDefaults() throws {
        let plan = try run([
            ["do": "open", "app": "Freeform"],
            ["do": "wait", "ms": 800],
            ["do": "click_at", "x": 0.5, "y": 0.5],
            ["do": "drag", "from": [0.1, 0.5], "to": ["ref": "g3:e9"]],
            ["do": "stroke", "points": [[0.3, 0.6], ["x": 0.5, "y": 0.7], [0.7, 0.6]], "space": "normalized"],
            ["do": "open", "url": "https://www.youtube.com/results?search_query=funny+cats"],
        ], ["target": "mac", "surface": "mac"])
        let steps = plan["steps"] as? [JSONObject] ?? []
        #expect(steps[2].string("space") == "normalized")
        #expect(steps[2]["clicks"] as? Int == 1)
        #expect(steps[2].string("button") == "left")
        #expect(steps[3]["duration_ms"] as? Int == 400)
        #expect(steps[4]["duration_ms"] as? Int == 600)
        #expect(plan.string("target") == "mac")
        #expect(HandsSchema.verbTiers[.clickAt] == .write && HandsSchema.verbTiers[.stroke] == .write)
    }

    @Test func unsafeOrMalformedDesktopStepsAreRefused() {
        let refused: [[JSONObject]] = [
            [["do": "open", "url": "file:///etc/passwd"]],
            [["do": "open", "url": "javascript:alert(1)"]],
            [["do": "open", "url": "data:text/html,hi"]],
            [["do": "open", "url": "x-apple.systempreferences:com.apple.preference.security"]],
            [["do": "open", "url": "https://example.com", "app": "Safari"]],
            [["do": "open"]],
            [["do": "open", "app": "/bin/sh"]],
            [["do": "open", "app": "../Foveo"]],
            [["do": "stroke", "points": [[0.5, 0.5]]]],
            [["do": "stroke", "points": Array(repeating: [0.5, 0.5], count: 65)]],
            [["do": "stroke", "points": [[0.1, 0.1, 0.1], [0.2, 0.2]]]],
            [["do": "click_at", "x": 0.5, "y": 0.5, "space": "screen"]],
            [["do": "click_at", "x": -0.1, "y": 0.5]],
            [["do": "click_at", "x": 0.5, "y": 0.5, "clicks": 3]],
            [["do": "drag", "from": [0.1, 0.1]]],
            [["do": "drag", "from": [0.1, 0.1], "to": ["css": "#x"]]],
            [["do": "stroke", "points": [[0.1, 0.1], [0.2, 0.2]], "duration_ms": 5000]],
        ]
        for steps in refused {
            #expect(throws: HandsValidator.Failure.self, "\(steps)") { try run(steps) }
        }
        #expect(throws: HandsValidator.Failure.self) { try run([["do": "wait", "ms": 1]], ["target": "mac:1"]) }
        #expect(throws: HandsValidator.Failure.self) { try run([["do": "wait", "ms": 1]], ["surface": "desktop"]) }
    }

    @Test func openTiersFollowThePolicy() {
        let policy: JSONObject = ["deny_apps": ["Freeform"]]
        #expect(HandsRules.ruleTier(["do": "open", "app": "freeform"], policy: policy) == "blocked")
        #expect(HandsRules.ruleTier(["do": "open", "app": "Preview"], policy: policy) == "navigate")
        #expect(HandsRules.ruleTier(["do": "open", "url": "https://www.youtube.com/"], policy: policy) == "navigate")
        #expect(HandsRules.ruleTier(["do": "open", "url": "chrome://settings"], policy: policy) == "blocked")
        #expect(HandsRules.ruleTier(["do": "stroke", "points": [[0, 0], [1, 1]]], policy: policy) == "write")
        #expect(HandsMacExecutor.openable("https://www.youtube.com/watch?v=1"))
        for raw in ["file:///tmp/x", "javascript:alert(1)", "https://", "ftp://example.com", "about:blank"] {
            #expect(!HandsMacExecutor.openable(raw), "\(raw)")
        }
    }

    // MARK: Points inside the window, and nowhere else

    @Test func pointsMapIntoTheWindowAndNeverOutsideIt() throws {
        let frame = CGRect(x: 100, y: 50, width: 800, height: 600)
        #expect(HandsPointer.map(0, 0, space: "normalized", in: frame) == CGPoint(x: 100, y: 50))
        #expect(HandsPointer.map(0.5, 0.5, space: "normalized", in: frame) == CGPoint(x: 500, y: 350))
        // The far edge stays one point inside, so it never lands on the window next door.
        #expect(HandsPointer.map(1, 1, space: "normalized", in: frame) == CGPoint(x: 899, y: 649))
        #expect(HandsPointer.map(40, 20, space: "window", in: frame) == CGPoint(x: 140, y: 70))
        for (x, y, space) in [(1.01, 0.5, "normalized"), (0.5, 2.0, "normalized"), (801.0, 10.0, "window"), (10.0, 601.0, "window"),
                              (-1.0, 0.0, "window"), (Double.nan, 0.5, "normalized"), (Double.infinity, 0.5, "window")] {
            #expect(HandsPointer.map(x, y, space: space, in: frame) == nil, "\(x) \(y) \(space)")
        }
        #expect(HandsPointer.map(0.5, 0.5, space: "normalized", in: .zero) == nil)
        #expect(try #require(HandsPointer.coordinates([0.25, 0.75])) == (0.25, 0.75))
        #expect(try #require(HandsPointer.coordinates(["x": 3, "y": 4] as JSONObject)) == (3, 4))
        #expect(HandsPointer.coordinates(["ref": "g1:e2"] as JSONObject) == nil)
    }

    @Test func strokePathIsEvenAndEndsWhereAsked() {
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)]
        let path = HandsPointer.path(through: corners, count: 21)
        #expect(path.count == 21)
        #expect(path.first == corners.first && path.last == corners.last)
        #expect(path[10] == CGPoint(x: 100, y: 0))
        let gaps = zip(path, path.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        #expect(gaps.allSatisfy { abs($0 - 10) < 0.001 }, "\(gaps)")
        #expect(HandsPointer.path(through: corners, count: 1).count == 3)
        #expect(HandsPointer.samples(duration: 600, points: 5) == 50)
        #expect(HandsPointer.samples(duration: 100, points: 64) == 64)

        // Every corner given is drawn as a corner, however few points the duration allows.
        let hook = [CGPoint(x: 0, y: 0), CGPoint(x: 4, y: 0), CGPoint(x: 4, y: 96)]
        let short = HandsPointer.path(through: hook, count: 8)
        #expect(short.count == 8)
        #expect(short[0] == hook[0] && short[1] == hook[1] && short.last == hook[2], "\(short)")
        #expect(short.dropFirst(2).allSatisfy { $0.x == 4 })
    }

    // MARK: Tagged gestures and the guaranteed release

    /// Posts into a list instead of the screen: tagged exactly as the real executor tags them.
    final class Recorder {
        let synthetic = HandsSynthetic()
        var events = [(type: CGEventType, at: CGPoint, tag: Int64, click: Int64)]()
        var onPost: ((Int) -> Void)?

        func post(_ event: CGEvent) {
            synthetic.stamp(event)
            events.append((event.type, event.location, event.getIntegerValueField(.eventSourceUserData),
                           event.getIntegerValueField(.mouseEventClickState)))
            onPost?(events.count)
        }
    }

    private func stroke(_ gate: HandsGate, _ recorder: Recorder, points: Int = 12) -> HandsPointer.Result {
        let path = HandsPointer.path(through: [CGPoint(x: 200, y: 200), CGPoint(x: 400, y: 260)], count: points)
        return HandsPointer.press(along: path, interval: 0, running: { gate.isRunning },
                                  event: { recorder.synthetic.mouse($0, at: $1) }, post: recorder.post, pause: { _ in })
    }

    @Test func aStrokeIsOneTaggedPressMoveAndRelease() {
        let gate = HandsGate()
        gate.begin()
        let recorder = Recorder()
        #expect(stroke(gate, recorder) == .completed)
        let types = recorder.events.map(\.type)
        #expect(types.first == .mouseMoved)
        #expect(types[1] == .leftMouseDown)
        #expect(types.filter { $0 == .leftMouseDragged }.count == 11)
        #expect(types.last == .leftMouseUp)
        #expect(recorder.events.last?.at == CGPoint(x: 400, y: 260))
        #expect(recorder.events.allSatisfy { $0.tag == HandsSynthetic.tag })
        // Foveo's own tagged moves never count as the person taking over.
        let tagged = recorder.synthetic.stamp(recorder.synthetic.mouse(.leftMouseDragged, at: CGPoint(x: 900, y: 900))!)
        #expect(gate.observe(type: .leftMouseDragged, event: tagged) == .ours)
        gate.end()
    }

    @Test func aTakeoverMidStrokeReleasesTheButtonAtOnce() {
        // The person moves the mouse, presses a key, or double-presses Esc while the button is held.
        let takeovers: [(String, (HandsGate) -> Void)] = [
            ("pointer", { $0.pauseByYou(.pointer) }),
            ("key", { gate in _ = gate.observe(type: .keyDown, event: CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_A), keyDown: true)!) }),
            ("double escape", { gate in
                let esc = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Escape), keyDown: true)!
                let now = HandsClockNs.now()
                _ = gate.observe(type: .keyDown, event: esc, now: now)
                _ = gate.observe(type: .keyDown, event: esc, now: now + 100_000_000)
            }),
            ("agent stop", { $0.stop(byYou: false, .agent) }),
        ]
        for (name, takeOver) in takeovers {
            let gate = HandsGate()
            gate.begin()
            let recorder = Recorder()
            recorder.onPost = { count in if count == 5 { takeOver(gate) } }
            #expect(stroke(gate, recorder, points: 40) == .interrupted, "\(name)")
            #expect(!gate.isRunning, "\(name)")
            let types = recorder.events.map(\.type)
            // Exactly one press and one release, the release last and where the pointer last was.
            #expect(types.filter { $0 == .leftMouseDown }.count == 1, "\(name)")
            #expect(types.filter { $0 == .leftMouseUp }.count == 1, "\(name)")
            #expect(types.last == .leftMouseUp, "\(name)")
            #expect(recorder.events.count == 6, "\(name): \(types)")
            #expect(recorder.events.last?.at == recorder.events[recorder.events.count - 2].at, "\(name)")
            #expect(recorder.events.allSatisfy { $0.tag == HandsSynthetic.tag }, "\(name)")
            gate.end()
        }
    }

    @Test func aGestureStoppedBeforeThePressSendsNoButtonAtAll() {
        let gate = HandsGate()
        gate.begin()
        gate.pauseByYou(.pointer)
        let recorder = Recorder()
        #expect(stroke(gate, recorder) == .notStarted)
        #expect(recorder.events.isEmpty)

        gate.resume()
        recorder.onPost = { count in if count == 1 { gate.pauseByYou(.pointer) } }
        #expect(stroke(gate, recorder) == .notStarted)
        #expect(recorder.events.map(\.type) == [.mouseMoved])
        gate.end()
    }

    @Test func aWindowThatComesOverTheStrokeStopsItAndReleasesTheButton() {
        let gate = HandsGate()
        gate.begin()
        let recorder = Recorder()
        let path = HandsPointer.path(through: [CGPoint(x: 200, y: 200), CGPoint(x: 400, y: 200)], count: 20)
        // Clear up to x 300; something covers the rest.
        let result = HandsPointer.press(along: path, interval: 0, running: { gate.isRunning }, clear: { $0.x < 300 },
                                        event: { recorder.synthetic.mouse($0, at: $1) }, post: recorder.post, pause: { _ in })
        #expect(result == .blocked)
        let types = recorder.events.map(\.type)
        #expect(types.filter { $0 == .leftMouseDown }.count == 1 && types.filter { $0 == .leftMouseUp }.count == 1)
        #expect(types.last == .leftMouseUp)
        #expect(recorder.events.allSatisfy { $0.at.x < 300 }, "\(recorder.events.map(\.at))")

        // Covered from the start: nothing at all is sent.
        let covered = Recorder()
        #expect(HandsPointer.press(along: path, interval: 0, running: { gate.isRunning }, clear: { _ in false },
                                   event: { covered.synthetic.mouse($0, at: $1) }, post: covered.post, pause: { _ in }) == .blocked)
        #expect(covered.events.isEmpty)
        gate.end()
    }

    @Test func somethingOverTheLastPointIsReportedAndTheButtonStillReleased() {
        let gate = HandsGate()
        gate.begin()
        let path = [CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 20)]
        // Clear for every event; covered by the time the release is due.
        let stroke = Recorder()
        var checks = 0
        let result = HandsPointer.press(along: path, interval: 0, running: { gate.isRunning }, clear: { _ in checks += 1; return checks <= 3 },
                                        event: { stroke.synthetic.mouse($0, at: $1) }, post: stroke.post, pause: { _ in })
        #expect(result == .blocked)
        #expect(stroke.events.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
        let click = Recorder()
        var clickChecks = 0
        #expect(HandsPointer.click(at: path[0], clicks: 2, right: false, interval: 0, running: { gate.isRunning },
                                   clear: { _ in clickChecks += 1; return clickChecks <= 2 },
                                   event: { click.synthetic.mouse($0, at: $1, clickState: $2) }, post: click.post, pause: { _ in }) == .blocked)
        #expect(click.events.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseUp])
        gate.end()
    }

    @Test func aPauseWhileAskingIsNeverAnAnswer() async {
        let gate = HandsGate()
        gate.begin()
        let mailbox = HandsMacExecutor.Mailbox()
        mailbox.beginAsk()
        gate.ask()
        async let answer = Task.detached { mailbox.waitAnswer(until: Date().addingTimeInterval(5), gate: gate) }.value
        try? await Task.sleep(nanoseconds: 150_000_000)
        gate.pauseByYou(.pill)
        try? await Task.sleep(nanoseconds: 150_000_000)
        // Resume at once: the wait still reports the pause, never a Skip.
        _ = gate.resume()
        #expect(await answer == "paused")

        // Pause and Resume both between two of its checks: the Resume itself reports the pause.
        let quick = HandsMacExecutor.Mailbox()
        quick.beginAsk()
        gate.ask()
        async let missed = Task.detached { quick.waitAnswer(until: Date().addingTimeInterval(5), gate: gate) }.value
        try? await Task.sleep(nanoseconds: 100_000_000)
        gate.pauseByYou(.pill)
        _ = gate.resume()
        quick.pauseEnded()
        #expect(await missed == "paused")
        gate.end()
    }

    @Test func noButtonGoesDownWithoutItsReleaseReady() {
        let gate = HandsGate()
        gate.begin()
        let recorder = Recorder()
        let noRelease: (CGEventType, CGPoint) -> CGEvent? = { type, at in
            type == .leftMouseUp || type == .rightMouseUp ? nil : recorder.synthetic.mouse(type, at: at)
        }
        let path = [CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 20)]
        #expect(HandsPointer.press(along: path, interval: 0, running: { gate.isRunning }, event: noRelease, post: recorder.post, pause: { _ in }) == .notStarted)
        #expect(HandsPointer.click(at: path[0], clicks: 1, right: true, interval: 0, running: { gate.isRunning },
                                   event: { type, at, _ in noRelease(type, at) }, post: recorder.post, pause: { _ in }) == .notStarted)
        #expect(!recorder.events.map(\.type).contains { [.leftMouseDown, .rightMouseDown].contains($0) })
        gate.end()
    }

    @Test func clicksAreSingleDoubleOrRightAndAlwaysReleased() {
        let gate = HandsGate()
        gate.begin()
        let point = CGPoint(x: 320, y: 240)
        func click(_ clicks: Int, right: Bool, _ recorder: Recorder) -> HandsPointer.Result {
            HandsPointer.click(at: point, clicks: clicks, right: right, interval: 0, running: { gate.isRunning },
                               event: { recorder.synthetic.mouse($0, at: $1, clickState: $2) }, post: recorder.post, pause: { _ in })
        }
        let double = Recorder()
        #expect(click(2, right: false, double) == .completed)
        #expect(double.events.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
        #expect(double.events.map(\.click) == [0, 1, 1, 2, 2])
        #expect(double.events.allSatisfy { $0.at == point && $0.tag == HandsSynthetic.tag })

        let right = Recorder()
        #expect(click(1, right: true, right) == .completed)
        #expect(right.events.map(\.type) == [.mouseMoved, .rightMouseDown, .rightMouseUp])

        // Taken over between the two clicks of a double click: the first is complete, the second never starts.
        let cut = Recorder()
        cut.onPost = { count in if count == 3 { gate.pauseByYou(.pointer) } }
        #expect(click(2, right: false, cut) == .interrupted)
        #expect(cut.events.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseUp])
        gate.end()
    }

    // MARK: Windows on every Space

    private func row(_ id: Int, pid: Int, app: String = "Notes", title: String = "Draft", layer: Int = 0,
                     bounds: CGRect = CGRect(x: 0, y: 0, width: 800, height: 600), alpha: Double = 1) -> [String: Any] {
        [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid, kCGWindowOwnerName as String: app,
         kCGWindowName as String: title, kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
         kCGWindowBounds as String: bounds.dictionaryRepresentation]
    }

    @Test func windowsOnOtherSpacesAreListedAfterTheOnesOnScreen() {
        let onScreen = [row(1, pid: 10, app: "WezTerm", title: "zsh"), row(2, pid: 11, app: "Finder", title: "Downloads")]
        let all = onScreen + [
            row(3, pid: 12, app: "Freeform", title: "Board"),          // another Space
            row(4, pid: 13, app: "Helper", title: ""),                  // untitled, elsewhere: a hidden helper
            row(5, pid: 14, app: "Agent", title: "Agent window"),       // a background app's window
            row(6, pid: 12, app: "Freeform", title: "Tiny", bounds: CGRect(x: 0, y: 0, width: 30, height: 20)),
            row(7, pid: 12, app: "Freeform", title: "Menu", layer: 24),
            row(8, pid: 15, app: "Ghost", title: "Invisible", alpha: 0),
            row(9, pid: 16, app: "", title: "No owner name"),
        ]
        let list = HandsWindows.merge(onScreen: onScreen, all: all) { $0 != 14 }
        #expect(list.map(\.id) == [1, 2, 3])
        #expect(list.map(\.onScreen) == [true, true, false])
        #expect(list[2].app == "Freeform" && list[2].title == "Board")
        // Without Screen Recording no title can be read: a window elsewhere is listed untitled, not dropped.
        let untitled = all.map { row -> [String: Any] in var copy = row; copy[kCGWindowName as String] = ""; return copy }
        let blind = HandsWindows.merge(onScreen: Array(untitled.prefix(2)), all: untitled, titled: false) { $0 != 14 }
        #expect(blind.map(\.id) == [1, 2, 3, 4])
    }

    @Test func aPointCoveredByAnotherWindowIsNotThisWindows() {
        let me = pid_t(1)
        let rows = [
            row(50, pid: Int(me), app: "Foveo", title: "Pill", layer: 101, bounds: CGRect(x: 0, y: 0, width: 2000, height: 2000)),
            row(40, pid: 9, app: "Menu bar", title: "", layer: 25, bounds: CGRect(x: 0, y: 0, width: 2000, height: 25)),
            row(30, pid: 7, app: "Notes", bounds: CGRect(x: 600, y: 300, width: 300, height: 300)),
            row(20, pid: 8, app: "Freeform", bounds: CGRect(x: 0, y: 0, width: 1200, height: 900)),
            row(10, pid: 6, app: "SecurityAgent", title: "", layer: 1000, bounds: CGRect(x: 1500, y: 0, width: 400, height: 400)),
        ]
        let security: (pid_t) -> Bool = { $0 == 6 }
        let cover = { (point: CGPoint, rows: [[String: Any]]) in
            HandsWindows.cover(at: point, in: rows, me: me, window: 20, pid: 8, companions: [], security: security)
        }
        // Foveo's own pill and brackets never count; a menu bar above is not a normal window.
        #expect(cover(CGPoint(x: 100, y: 100), rows) == .clear)
        #expect(cover(CGPoint(x: 100, y: 10), rows) == .clear)
        // Another app's window in front covers that point, and says which and where.
        guard case .covered(let blocker) = cover(CGPoint(x: 700, y: 400), rows) else { Issue.record("not covered"); return }
        #expect(blocker.pid == 7 && blocker.app == "Notes" && blocker.title == "Draft")
        // Rows come front to back, and a security prompt counts at any level.
        let prompt = [row(10, pid: 6, app: "SecurityAgent", title: "", layer: 1000, bounds: CGRect(x: 0, y: 0, width: 400, height: 400))] + rows
        #expect(cover(CGPoint(x: 100, y: 100), prompt) == .security)
        // Nowhere on screen (moved or another Space): never pressed.
        #expect(cover(CGPoint(x: 1300, y: 950), rows) == .missing)
    }

    // MARK: Which apps Hands opens

    @Test func hardStopsAndAskFirstApps() {
        #expect(HandsGuard.stop(app: "io.github.leonmiltiadou.foveo") == .foveo)
        #expect(HandsGuard.stop(app: "io.github.leonmiltiadou.foveo.dev") == .foveo)
        #expect(HandsGuard.stop(app: "com.apple.loginwindow") == .systemSecurity)
        #expect(HandsGuard.stop(app: "com.apple.SecurityAgent") == .systemSecurity)
        #expect(HandsGuard.stop(app: "com.apple.freeform") == nil)
        #expect(HandsGuard.askFirst(bundle: "com.apple.Terminal"))
        #expect(HandsGuard.askFirst(bundle: "com.github.wez.wezterm"))
        #expect(HandsGuard.askFirst(bundle: "com.apple.systempreferences"))
        // Password managers are hard stops now, never merely ask-first.
        #expect(!HandsGuard.askFirst(bundle: "com.1password.1password"))
        #expect(HandsGuard.stop(app: "com.1password.1password") == .passwordManager)
        #expect(HandsGuard.askFirst(bundle: "com.apple.MobileSMS"))
        #expect(!HandsGuard.askFirst(bundle: "com.apple.freeform"))
        // Chrome windows belong to Foveo for Chrome only while it is connected; otherwise the agent may use them.
        #expect(HandsGuard.stop(bundle: "com.google.Chrome", own: false, window: 1, title: "YouTube", browsers: .chromeTaken) == .browser)
        #expect(HandsGuard.stop(bundle: "com.google.Chrome", own: false, window: 1, title: "YouTube", browsers: .allowed) == nil)
        #expect(HandsGuard.stop(bundle: "com.apple.systempreferences", own: false, window: 1, title: "Privacy & Security", browsers: .allowed) == .systemSecurity)
        #expect(HandsGuard.stop(bundle: "", own: true, window: 999_999, title: "", browsers: .allowed) == .foveo)
    }

    private func fakeApp(_ folder: URL, _ name: String, bundle: String) throws {
        let contents = folder.appendingPathComponent("\(name).app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: [String: Any] = ["CFBundleIdentifier": bundle, "CFBundleName": name, "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
    }

    @Test func appsAreFoundByNameOrBundleIdInTheUsualFolders() throws {
        let root = try TempFolder().url
        let apps = root.appendingPathComponent("Applications"), system = root.appendingPathComponent("System")
        try fakeApp(apps, "Freeform", bundle: "com.example.freeform")
        try fakeApp(system, "Preview", bundle: "com.example.preview")
        let folders = [apps, system]
        let byBundle: (String) -> URL? = { $0 == "com.example.preview" ? system.appendingPathComponent("Preview.app") : nil }
        func find(_ query: String) -> HandsApps.Found? { HandsApps.find(query, folders: folders, running: [], byBundle: byBundle) }
        #expect(find("Freeform")?.bundle == "com.example.freeform")
        #expect(find("freeform")?.bundle == "com.example.freeform")
        #expect(find("Freeform.app")?.name == "Freeform")
        #expect(find("Preview")?.url.lastPathComponent == "Preview.app")
        #expect(find("com.example.preview")?.name == "Preview")
        // A name never becomes a path.
        for query in ["", "  ", "../Applications/Freeform", "/Applications/Freeform", "Free/form", "x:y", "Nope"] {
            #expect(find(query) == nil, "\(query)")
        }
    }

    // MARK: A plan on "mac", before any window

    private func onMac(_ id: String, _ steps: [JSONObject]) -> JSONObject {
        ["id": id, "kind": "run", "plan_id": "p_\(id)", "approval": "builtin", "ask": [Int](),
         "plan": ["target": "mac", "intent": "Open an app", "finish": "none", "steps": steps] as JSONObject]
    }

    @Test(.timeLimit(.minutes(1))) func aPlanOnMacChecksEveryAppBeforeAnythingOpens() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let sink = HandsLabHarness.Sink()
        executor.sink = sink
        let opens = HandsAtomic(0)
        let apps: [String: HandsApps.Found] = [
            "Foveo": .init(url: URL(fileURLWithPath: "/Applications/Foveo.app"), bundle: "io.github.leonmiltiadou.foveo", name: "Foveo"),
            "loginwindow": .init(url: URL(fileURLWithPath: "/System/Library/CoreServices/loginwindow.app"), bundle: "com.apple.loginwindow", name: "loginwindow"),
            "Terminal": .init(url: URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app"), bundle: "com.apple.Terminal", name: "Terminal"),
            "Freeform": .init(url: URL(fileURLWithPath: "/System/Applications/Freeform.app"), bundle: "com.apple.freeform", name: "Freeform"),
        ]
        let safari = HandsApps.Found(url: URL(fileURLWithPath: "/Applications/Safari.app"), bundle: "com.apple.Safari", name: "Safari")
        executor.opener = HandsOpener(find: { apps[$0] }, handler: { $0.host == "nobrowser.test" ? nil : safari },
                                      app: { _ in opens.value += 1; return .failure(.init(code: "live_input_off")) },
                                      url: { _ in opens.value += 1; return .failure(.init(code: "live_input_off")) })
        func result(_ steps: [JSONObject]) async throws -> JSONObject {
            executor.receive(onMac(UUID().uuidString, steps))
            return try await sink.next()
        }

        // Nothing that needs a window runs before an open; a plain wait does.
        let press = try await result([["do": "press", "target": ["role": "button", "name": "Save"]]])
        #expect(press.string("status") == "stopped" && press.string("reason") == "no_window", "\(press)")
        #expect(try await result([["do": "wait", "ms": 10]]).string("status") == "done")
        let draw = try await result([["do": "stroke", "points": [[0.1, 0.1], [0.9, 0.9]]]])
        #expect(draw.string("reason") == "no_window")

        // Hard stops: Foveo itself and the login window never open.
        let own = try await result([["do": "open", "app": "Foveo"]])
        #expect(own.string("status") == "denied" && own.string("reason") == "foveo_ui", "\(own)")
        let login = try await result([["do": "open", "app": "loginwindow"]])
        #expect(login.string("status") == "denied" && login.string("reason") == "system_security")
        let missing = try await result([["do": "open", "app": "Nope"]])
        #expect(missing.string("reason") == "app_not_found")
        #expect(missing.string("context").contains("Nope"))

        // A terminal asks the person in the pill first under confirm_risky; declined, nothing opens.
        var terminal = onMac("terminal", [["do": "open", "app": "Terminal"]])
        terminal["trust_mode"] = "confirm_risky"
        executor.receive(terminal)
        let deadline = Date().addingTimeInterval(10)
        while !sink.kinds.contains("step.asking"), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(sink.kinds.contains("step.asking"))
        // A Pause while it asks decides nothing: after Resume it asks again.
        executor.pausePressed()
        let asked = sink.kinds.filter { $0 == "step.asking" }.count
        try await Task.sleep(nanoseconds: 200_000_000)
        executor.resumePressed()
        let again = Date().addingTimeInterval(10)
        while sink.kinds.filter({ $0 == "step.asking" }).count == asked, Date() < again { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(sink.kinds.filter { $0 == "step.asking" }.count == asked + 1)
        executor.answerPressed("deny")
        let declined = try await sink.next()
        #expect(declined.string("status") == "denied" && declined.string("reason") == "app_declined", "\(declined)")
        #expect(opens.value == 0)

        // An ordinary app reaches the opener, which in tests refuses (no live input): still nothing opens.
        let freeform = try await result([["do": "open", "app": "Freeform"], ["do": "click_at", "x": 0.5, "y": 0.5]])
        #expect(freeform.string("reason") == "live_input_off", "\(freeform)")
        #expect((freeform["steps"] as? [JSONObject])?.map { $0.string("status") } == ["failed", "not_run"])
        #expect(opens.value == 1)
        // So does a URL, once a browser answers for it; with none, nothing opens.
        #expect(try await result([["do": "open", "url": "https://example.com/"]]).string("reason") == "live_input_off")
        #expect(opens.value == 2)
        #expect(try await result([["do": "open", "url": "https://nobrowser.test/"]]).string("reason") == "app_not_found")
        #expect(opens.value == 2)

        // The deny list counts for the app the executor actually found, whatever the agent called it.
        let folder = try TempFolder().url
        let store = HandsPolicyStore(directory: folder)
        try PrivateFile.write(Data(#"{"enabled": true, "deny_apps": ["com.apple.freeform", "Safari"]}"#.utf8), to: store.file)
        #expect(store.policy["deny_apps"] as? [String] == ["com.apple.freeform", "Safari"])
        executor.setPolicy(store)
        let denied = try await result([["do": "open", "app": "Freeform"]])
        #expect(denied.string("status") == "denied" && denied.string("reason") == "denied_app", "\(denied)")
        // A URL whose browser is denied never opens either.
        let browser = try await result([["do": "open", "url": "https://example.com/"]])
        #expect(browser.string("status") == "denied" && browser.string("reason") == "denied_app", "\(browser)")
        #expect(opens.value == 2)

        // Under external approval an ask_apps app is the decider's call, by the app found, every plan: an
        // Allow the person gave for one plan never carries to the next.
        try PrivateFile.write(Data(#"{"enabled": true, "ask_apps": ["com.apple.freeform"]}"#.utf8), to: store.file)
        executor.setPolicy(store)
        func waitFor(_ kind: String, count: Int) async throws {
            let until = Date().addingTimeInterval(10)
            while sink.kinds.filter({ $0 == kind }).count < count, Date() < until { try await Task.sleep(nanoseconds: 20_000_000) }
            #expect(sink.kinds.filter { $0 == kind }.count == count, "\(kind)")
        }
        func external(_ id: String) -> JSONObject {
            var command = onMac(id, [["do": "open", "app": "Freeform"]])
            command["approval"] = "external"
            return command
        }
        let requests = sink.kinds.filter { $0 == "decision.request" }.count
        let asks = sink.kinds.filter { $0 == "step.asking" }.count
        executor.receive(external("ext-1"))
        try await waitFor("decision.request", count: requests + 1)
        executor.receive(["kind": "decide", "step": 1, "decision": "ask_human"])
        try await waitFor("step.asking", count: asks + 1)
        executor.answerPressed("allow")
        #expect(try await sink.next().string("reason") == "live_input_off")
        #expect(opens.value == 3)
        executor.receive(external("ext-2"))
        try await waitFor("decision.request", count: requests + 2)
        executor.receive(["kind": "decide", "step": 1, "decision": "deny"])
        let refused = try await sink.next()
        #expect(refused.string("status") == "denied" && refused.string("reason") == "denied", "\(refused)")
        #expect(opens.value == 3)
        withExtendedLifetime(sink) {}
    }
}
