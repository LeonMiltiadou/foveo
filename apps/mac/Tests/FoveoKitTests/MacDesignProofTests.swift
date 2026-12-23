import AppKit
import SwiftUI
import Testing
@testable import FoveoKit

/// The five Mac surfaces against the Mac app design: layout facts as tests, and (with FOVEO_MAC_PROOFS set)
/// Dark and Light PNGs of each surface for a side-by-side look.
@MainActor
struct MacDesignProofTests {
    // MARK: Layout facts

    @Test func capturesGroupByDay() {
        let calendar = Calendar(identifier: .gregorian)
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 9, minute: 44))!
        func item(_ name: String, _ ago: TimeInterval) -> LibraryIndex.Item {
            LibraryIndex.Item(url: URL(fileURLWithPath: "/tmp/\(name).png"), kind: .still,
                              created: now.addingTimeInterval(-ago), folder: nil)
        }
        let items = [item("a", 120), item("b", 3600), item("c", 86_400), item("d", 3 * 86_400), item("e", 30 * 86_400)]
        let groups = CaptureGroups.make(items, now: now, calendar: calendar)
        #expect(groups.map(\.title) == ["Today", "Yesterday", "Earlier this week", "Earlier"])
        #expect(groups.map { $0.items.map(\.name) } == [["a", "b"], ["c"], ["d"], ["e"]])
    }

    @Test func relativeTimesAreCalm() {
        let now = Date()
        #expect(RelativeStamp.text(for: now.addingTimeInterval(-20), now: now) == "Just now")
        #expect(RelativeStamp.text(for: now.addingTimeInterval(-120), now: now) == "2 min ago")
        #expect(RelativeStamp.text(for: now.addingTimeInterval(-120), now: now, suffix: false) == "2 min")
        #expect(RelativeStamp.caption(pins: 3, date: now.addingTimeInterval(-120), now: now) == "3 pins · 2 min ago")
        #expect(RelativeStamp.caption(pins: 1, date: now.addingTimeInterval(-1080), now: now, suffix: false) == "1 pin · 18 min")
        #expect(RelativeStamp.caption(pins: 0, date: now.addingTimeInterval(-120), now: now) == "2 min ago")
    }

    @Test func hubLinesStayShort() {
        let activity = InboxActivity()
        activity.online = true
        activity.clients = ["Claude Code", "Cursor"]
        #expect(activity.targetSummary == "Claude Code & Cursor")
        #expect(activity.shortTarget == "2 agents")
        activity.clients = ["Claude Code", "Cursor", "Codex"]
        #expect(activity.targetSummary == "Claude Code + 2 more")
        activity.clients = []
        activity.configuredAgents = []
        #expect(activity.shortTarget == "This Mac")
        activity.destination = "https://studio.example.ts.net"
        #expect(activity.shortTarget == "studio" && activity.targetSummary == "studio")
    }

    @Test func inboxRowsReadLikeTheDesign() {
        let created = Date().addingTimeInterval(-120).ISO8601Format()
        var batch = BatchSummary(batchId: "#3", status: .queued, readBy: nil, readAt: nil, prompt: "p", pinCount: 3,
                                 createdAt: created, title: "Checkout button clip", targetName: "Claude Code")
        #expect(StudioInbox.title(for: batch, captures: []) == "Checkout button clip")
        #expect(StudioInbox.rowSubtitle(for: batch) == "3 pins · Claude Code · 2 min ago")
        #expect(StudioInbox.statusPhrase(for: batch) == "Not picked up yet")
        batch.status = .read
        batch.pins = [BatchPin(id: "a", number: 1, note: "x", status: "resolved"),
                      BatchPin(id: "b", number: 2, note: "y", status: "open")]
        #expect(StudioInbox.rowSubtitle(for: batch) == "2 pins · 1 of 2 done · Claude Code · 2 min ago")
        #expect(StudioInbox.statusPhrase(for: batch) == "Reading")
    }

    // MARK: Proof renders

    @Test func renderMacSurfaces() async throws {
        guard let output = ProcessInfo.processInfo.environment["FOVEO_MAC_PROOFS"], !output.isEmpty else { return }
        Outside.makeInert()
        let folder = try TempFolder()
        let now = Date()
        let specs: [(title: String, page: ProofPage.Kind, ago: TimeInterval, notes: [String])] = [
            ("Checkout button clip", .checkout, 120, [
                "Button label clips at this width. It should read “Pay £48.00 securely” on one line.",
                "Total row sits a few pixels right of the rows above it.",
                "Redacted a live key here. Move it out of the client bundle.",
            ]),
            ("Settings alignment", .settings, 18 * 60, ["Toggle column drifts right of the inputs.", "Save button needs more air."]),
            ("API key redaction", .keys, 3600, ["Never show a live key in full."]),
            ("Revenue chart spacing", .overview, 86_400 + 600, ["Bars need a consistent gap.", "Label the axis."]),
            ("Order summary copy", .checkout, 2 * 86_400, ["Say “incl. VAT” under the total."]),
            ("Workspace form", .settings, 3 * 86_400, []),
        ]
        var shots: [Shot] = []
        for spec in specs {
            let url = folder.url.appendingPathComponent("Screenshot \(shots.count).png")
            let image = try ProofPage.render(spec.page, size: CGSize(width: 1440, height: 900))
            try ImageFile.writePNG(image, to: url, pixelScale: 1)
            let anchors = ProofPage.anchors(spec.page)
            if !spec.notes.isEmpty {
                let markup = Markup(items: spec.notes.enumerated().map { i, note in
                    Annotation(tool: .counter, points: [anchors[i % anchors.count]], color: .coral, width: StrokeSize.medium.width,
                               text: note, number: i + 1)
                })
                #expect(markup.save(for: url))
            }
            Usage.update(url) { $0.app = "Safari"; $0.window = spec.title }
            try FileManager.default.setAttributes([.creationDate: now.addingTimeInterval(-spec.ago)], ofItemAtPath: url.path)
            shots.append(Shot(url: url))
        }
        // A redacted live key on the API keys shot.
        var keys = Markup.load(for: shots[2].url) ?? Markup()
        keys.items.append(Annotation(tool: .redact, points: [CGPoint(x: 600, y: 190), CGPoint(x: 900, y: 230)], color: .coral,
                                     width: StrokeSize.medium.width))
        #expect(keys.save(for: shots[2].url))
        // The newest capture: a screen recording with keyframes, two timed pins and a redaction.
        let movie = folder.url.appendingPathComponent("Billing flow bug.mov")
        let moviePage = try ProofPage.render(.settings, size: CGSize(width: 1440, height: 900))
        try SyntheticMovie.make(movie, size: CGSize(width: 1440, height: 900), fps: 10, duration: 6.4) { context, t in
            context.saveGState()
            context.translateBy(x: 0, y: 900)
            context.scaleBy(x: 1, y: -1)
            context.draw(moviePage, in: CGRect(x: 0, y: 0, width: 1440, height: 900))
            context.restoreGState()
            guard t >= 2 else { return }
            context.setFillColor(CGColor(red: 0.88, green: 0.32, blue: 0.24, alpha: 1))
            context.fill(CGRect(x: 980, y: 760, width: 400, height: 70))
        }
        var recording = VideoEdits()
        recording.frames = [0, 2, 3.7, 5.1, 6.4].map { VideoEdits.Frame(time: $0, reason: $0 == 0 ? .start : $0 == 6.4 ? .end : .change) }
        recording.addPin(at: 2.0, x: 0.8, y: 0.12, note: "Confirm button label is cut off.")
        recording.addPin(at: 5.1, x: 0.7, y: 0.2, note: "The 502 toast says retry, but there is no Retry button.")
        recording.addRedaction(from: CGPoint(x: 0.45, y: 0.5), to: CGPoint(x: 0.7, y: 0.56))
        #expect(Markup(video: recording).save(for: movie))
        Usage.update(movie) { $0.window = "Billing flow bug" }
        try FileManager.default.setAttributes([.creationDate: now.addingTimeInterval(-30)], ofItemAtPath: movie.path)
        let local = BridgeSettings.defaultURL
        for (i, batch) in ["#3", "#2", "#4", "#1"].enumerated() {
            Usage.used(shots[[0, 1, 2, 3][i]].url, how: "send-to-ai", receipt: Usage.receiptKey(batch, destination: local))
        }
        let index = LibraryIndex()
        index.show(LibraryIndex.scan(roots: [folder.url], libraryRoot: folder.url, saveFolder: folder.url,
                                     usedDays: 3, untouchedDays: 14))
        #expect(index.items.first?.kind == .video && index.items.first?.keyframes.count == 5)
        #expect(index.items.first?.pinTimes == [2.0, 5.1] && index.items.first?.redactionCount == 1)
        #expect(index.items.first?.app == "Screen")
        #expect(index.items[1].pinCount == 3 && index.items[1].title == "Checkout button clip")
        #expect(index.items.first { $0.title == "API key redaction" }?.redactionCount == 1)

        func pins(_ notes: [String], done: Int = 0) -> [BatchPin] {
            notes.enumerated().map { BatchPin(id: "\($0)", number: $0 + 1, note: $1, status: $0 < done ? "resolved" : "open") }
        }
        let activity = InboxActivity()
        activity.online = true
        activity.clients = ["Claude Code", "Cursor"]
        activity.recent = [
            BatchSummary(batchId: "#3", status: .queued, readBy: nil, readAt: nil, prompt: "Check Foveo batch #3 (get_pins).",
                         pinCount: 3, createdAt: now.addingTimeInterval(-120).ISO8601Format(), title: specs[0].title,
                         targetName: "Claude Code", pins: pins(specs[0].notes)),
            BatchSummary(batchId: "#2", status: .read, readBy: "cursor", readAt: now.ISO8601Format(),
                         prompt: "Check Foveo batch #2 (get_pins).", pinCount: 2,
                         createdAt: now.addingTimeInterval(-18 * 60).ISO8601Format(), title: specs[1].title,
                         pins: pins(specs[1].notes, done: 1)),
            BatchSummary(batchId: "#4", status: .queued, readBy: nil, readAt: nil, prompt: "Check Foveo batch #4 (get_pins).",
                         pinCount: 1, createdAt: now.addingTimeInterval(-3600).ISO8601Format(), title: specs[2].title,
                         targetName: "Claude Code", pins: pins(specs[2].notes)),
            BatchSummary(batchId: "#1", status: .resolved, readBy: "codex", readAt: now.ISO8601Format(),
                         prompt: "Check Foveo batch #1 (get_pins).", pinCount: 2,
                         createdAt: now.addingTimeInterval(-86_400).ISO8601Format(), title: specs[3].title,
                         resolvedAt: now.ISO8601Format(), pins: pins(specs[3].notes, done: 2)),
        ]
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let setup = BridgeSetup(saved: local)
        setup.connected = true
        setup.status = "Ready on this Mac"
        setup.agents = ["Claude Code", "Cursor", "Codex", "Claude Desktop"]
        setup.enabled = ["Claude Code", "Cursor"]
        setup.activeAgents = ["Claude Code", "Cursor"]
        setup.discovery.machines = [
            NearbyMachine(address: try BridgeClient.endpoint("https://studio.example.ts.net"), network: "Tailscale",
                          supportsTailscalePair: true),
        ]

        let proofHands: @MainActor () -> HandsSettingsModel = {
            HandsSettingsModel(snapshot: HandsSettingsSnapshot(enabled: true, accessibility: true, chrome: false, recent: [
                HandsActivity(id: "p3", time: now.addingTimeInterval(-240), intent: "Fill in the sign-up form",
                              outcome: "done", tookOver: false),
                HandsActivity(id: "p2", time: now.addingTimeInterval(-3_600), intent: "Rename the draft and save it",
                              outcome: "paused", tookOver: true),
                HandsActivity(id: "p1", time: now.addingTimeInterval(-86_400), intent: "Archive last week's receipts",
                              outcome: "stopped", tookOver: false),
            ], agents: [
                HandsAgentRow(name: "Claude Code", state: .liveWithHands, live: true),
                HandsAgentRow(name: "Claude Desktop", state: .needsReload, live: true),
                HandsAgentRow(name: "Cursor", state: .configured),
                HandsAgentRow(name: "Codex", state: .notConnected),
            ], eyesRemoteHost: "studio.local"))
        }
        HandsSettingsModel.make = proofHands
        defer { HandsSettingsModel.make = { HandsSettingsModel() } }
        let state = StudioState(defaults: preferences.defaults)
        try await render(MenuBarProof(index: index, activity: activity), "menubar", CGSize(width: 380, height: 470), output)
        let pausedSession = HandsSession()
        pausedSession.report(.touch(agent: "claude-code"))
        pausedSession.report(.paused(byYou: true))
        try await render(MenuBarProof(index: index, activity: activity, handsSession: pausedSession),
                         "menubar-hands-paused", CGSize(width: 380, height: 560), output)
        func studio(_ name: String, _ size: CGSize = CGSize(width: 1220, height: 760)) async throws {
            try await render(StudioView(index: index, state: state, activity: activity, setup: setup, version: "0.2.0"),
                             name, size, output)
        }
        try await studio("studio")
        try await studio("studio-min", FoveoStudioWindow.size)
        state.navigate(.captures(.videos))
        try await studio("studio-videos")
        state.navigate(.captures(.all))
        state.navigate(.inbox)
        state.inboxSelectedID = "#2"
        try await studio("inbox")
        state.inboxSelectedID = "#3"
        try await studio("inbox-open")
        try await studio("inbox-compact", CGSize(width: 900, height: 560))

        let model = try #require(EditorModel(shot: shots[0]))
        model.tool = .counter
        let editor = EditorView(model: model, canvas: CanvasView(model: model), copy: {}, done: {},
                                activity: activity)
        try await render(editor, "editor", CGSize(width: 1220, height: 760), output)
        state.navigate(.captures(.all))
        state.edit(shots[1])
        try await render(StudioView(index: index, state: state, activity: activity, setup: setup), "editor-inline",
                         CGSize(width: 1220, height: 760), output)
        state.finish()

        // Hands and Settings inside Studio, at the usual size, the smallest window and a compact one.
        state.navigate(.hands)
        try await studio("studio-hands")
        try await studio("studio-hands-min", FoveoStudioWindow.size)
        try await studio("studio-hands-compact", CGSize(width: 900, height: 560))
        for section in SettingsSection.allCases {
            state.navigate(.settings(section))
            try await studio("studio-settings-\(section.rawValue)")
        }
        state.navigate(.settings(.general))
        try await studio("studio-settings-compact", CGSize(width: 900, height: 560))
        HandsSettingsModel.make = { HandsSettingsModel(snapshot: HandsSettingsSnapshot()) }
        state.navigate(.hands)
        try await studio("studio-hands-off")
        state.navigate(.captures(.all))
        HandsSettingsModel.make = proofHands
        try await render(HandsSettingsView(model: HandsSettingsModel.make()).background(FoveoTheme.canvas), "hands-settings-full",
                         CGSize(width: StudioPaneLayout.paneSize.width, height: 1800), output)
        let pausedSettings = HandsSettingsModel(snapshot: HandsSettingsModel.make().snapshot, session: pausedSession, actions: HandsSessionControlActions())
        try await render(HandsSettingsView(model: pausedSettings).background(FoveoTheme.canvas), "hands-settings-paused",
                         CGSize(width: StudioPaneLayout.paneSize.width, height: 640), output)
        // Foveo for Chrome connected (the proof above shows its Connect button).
        let chromeConnected = HandsSettingsModel.make()
        chromeConnected.snapshot.chrome = true
        try await render(HandsSettingsView(model: chromeConnected).background(FoveoTheme.canvas), "hands-settings-chrome-connected",
                         CGSize(width: StudioPaneLayout.paneSize.width, height: 1800), output)
        for (name, snapshot, dot) in HandsBarProofs.all() {
            let height: CGFloat = snapshot.state == .asking ? 300 : 130
            try await render(HandsProof { HandsBarView(snapshot: snapshot, dot: dot) }, "hands-bar-\(name)", CGSize(width: 640, height: height), output)
        }
        // Studio → Hands → Tidy desktop, with a setting changed from its default.
        let tidy = HandsSettingsModel.make()
        tidy.snapshot.desktop = HandsDesktopSettings(tidy: true, maxVisible: 1, park: "minimize", onEnd: "hide")
        tidy.snapshot.idleEndMinutes = 30
        try await render(HandsSettingsView(model: tidy).background(FoveoTheme.canvas), "hands-settings-tidy",
                         CGSize(width: StudioPaneLayout.paneSize.width, height: 1800), output)
        try await render(HandsProof { HandsBracketsView(ripple: 0).frame(width: 180, height: 44) }, "hands-brackets",
                         CGSize(width: 320, height: 140), output)
        let shortcuts = KeyboardShortcutsView {}
        try await render(shortcuts, "shortcuts", NSHostingView(rootView: shortcuts).fittingSize, output)
        for step in WelcomeStep.allCases {
            try await render(WelcomeView(permitted: step == .permission, login: false) {}, "welcome-\(step.rawValue)",
                             WelcomeWindow.size, output)
        }
    }

    /// The Video Review & Pin editor on a real recording: an upgrade popover that clips and flickers.
    @Test func renderVideoEditor() async throws {
        guard let output = ProcessInfo.processInfo.environment["FOVEO_MAC_PROOFS"], !output.isEmpty else { return }
        Outside.makeInert()
        let folder = try TempFolder()
        let url = folder.url.appendingPathComponent("Upgrade modal flicker.mov")
        let page = try ProofPage.render(.checkout, size: CGSize(width: 1440, height: 900))
        try SyntheticMovie.make(url, size: CGSize(width: 1440, height: 900), fps: 10, duration: 6.4) { context, t in
            context.saveGState()
            context.translateBy(x: 0, y: 900)
            context.scaleBy(x: 1, y: -1)
            context.draw(page, in: CGRect(x: 0, y: 0, width: 1440, height: 900))
            context.restoreGState()
            guard t >= 2.1 && t < 5.0 else { return }
            // "Choose a plan" opens behind the sticky header, and flickers before it closes.
            let flicker = t >= 3.6 && t < 4.15
            let card = CGRect(x: 980, y: flicker ? 40 : 56, width: 300, height: 250)
            context.setShadow(offset: CGSize(width: 0, height: 14), blur: 36, color: CGColor(gray: 0, alpha: 0.22))
            context.setFillColor(CGColor(gray: 1, alpha: flicker ? 0.45 : 1))
            context.addPath(CGPath(roundedRect: card, cornerWidth: 16, cornerHeight: 16, transform: nil))
            context.fillPath()
            context.setShadow(offset: .zero, blur: 0)
            context.setFillColor(CGColor(red: 0.08, green: 0.08, blue: 0.09, alpha: flicker ? 0.4 : 1))
            context.fill(CGRect(x: card.minX + 22, y: card.maxY - 62, width: card.width - 44, height: 44))
            context.setStrokeColor(CGColor(gray: 0.85, alpha: 1))
            context.setLineWidth(2)
            for row in 0..<2 { context.stroke(CGRect(x: card.minX + 22, y: card.minY + 70 + CGFloat(row) * 58, width: card.width - 44, height: 46)) }
            // The sticky header is drawn over the top of the popover: the bug.
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1440, height: 80))
        }
        let shot = Shot(url: url)
        var edits = VideoEdits()
        edits.addPin(at: 2.1, x: 0.785, y: 0.12, note: "Popover opens behind the sticky header, so its title and first plan are cut off. It should sit above the header or flip below the button.")
        edits.addPin(at: 3.8, x: 0.78, y: 0.2, note: "Flickers again before it closes.")
        edits.addRedaction(from: CGPoint(x: 0.622, y: 0.492), to: CGPoint(x: 0.907, y: 0.55))
        edits.voice = [.init(time: 1.4, text: "When I click Upgrade,"), .init(time: 2.1, text: "the popover flashes behind the sticky bar"),
                       .init(time: 3.8, text: "and flickers again before it closes.")]
        #expect(Markup(video: edits).save(for: url))

        let activity = InboxActivity()
        activity.online = true
        activity.clients = ["Claude Code"]
        let model = VideoEditorModel(shot: shot)
        model.attach()
        defer { model.detach() }
        await model.load()
        if let extra = model.edits.frames.first(where: { !model.edits.isLocked($0) && $0.reason == .change }) {
            model.edits.toggle(extra.id)
        }
        model.seek(2.1)
        try await Task.sleep(for: .milliseconds(600))
        try await render(VideoEditorView(model: model, done: {}), "video-editor", CGSize(width: 1220, height: 760), output)
        try await render(VideoEditorView(model: model, done: {}), "video-editor-compact", CGSize(width: 900, height: 600), output)

        let index = LibraryIndex()
        index.show(LibraryIndex.scan(roots: [folder.url], libraryRoot: folder.url, saveFolder: folder.url, usedDays: 3, untouchedDays: 14))
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let state = StudioState(defaults: preferences.defaults)
        state.edit(shot)
        let inline = try #require(state.video)
        await inline.load()
        inline.seek(3.8)
        inline.tool = .redact
        try await Task.sleep(for: .milliseconds(600))
        try await render(StudioView(index: index, state: state, activity: activity), "video-editor-inline",
                         CGSize(width: 1220, height: 760), output)
        state.finish()
    }

    /// The editors zoomed in, with the status-line control: Fit, zoomed, and zoomed in a half-screen window.
    @Test func renderZoomedEditors() async throws {
        guard let output = ProcessInfo.processInfo.environment["FOVEO_MAC_PROOFS"], !output.isEmpty else { return }
        Outside.makeInert()
        let folder = try TempFolder()
        let url = folder.url.appendingPathComponent("Checkout button clip.png")
        let page = try ProofPage.render(.checkout, size: CGSize(width: 2880, height: 1800))
        try ImageFile.writePNG(page, to: url, pixelScale: 2)
        let anchors = ProofPage.anchors(.checkout).map { CGPoint(x: $0.x * 2, y: $0.y * 2) }
        let notes = ["Button label clips at this width.", "Total row sits a few pixels right.", "Spacing between rows is uneven."]
        let markup = Markup(items: notes.enumerated().map { i, note in
            Annotation(tool: .counter, points: [anchors[i]], color: .coral, width: StrokeSize.medium.width * 2, text: note, number: i + 1)
        } + [Annotation(tool: .redact, points: [CGPoint(x: 1500, y: 880), CGPoint(x: 2100, y: 960)], color: .coral, width: 9, solid: true)])
        #expect(markup.save(for: url))
        Usage.update(url) { $0.app = "Safari"; $0.window = "Checkout button clip" }
        let model = try #require(EditorModel(shot: Shot(url: url)))
        let canvas = CanvasView(model: model)
        let editor = EditorView(model: model, canvas: canvas, copy: {}, done: {})
        let focus = anchors[0]
        func zoom(_ level: CGFloat) -> @MainActor () -> Void {
            { model.setZoom(level, around: model.geometry(viewSize: model.viewSize).toView(focus)) }
        }
        model.selection = model.markup.pins.first?.id
        try await render(editor, "zoom-editor-fit", CGSize(width: 1220, height: 760), output)
        try await render(editor, "zoom-editor-zoomed", CGSize(width: 1220, height: 760), output, settle: zoom(2.6))
        model.zoomToFit()
        try await render(editor, "zoom-editor-narrow-zoomed", CGSize(width: 720, height: 520), output, settle: zoom(3))
        model.zoomToFit()
        model.showsPins = false
        try await render(editor, "zoom-editor-narrow-notes-hidden", CGSize(width: 720, height: 520), output, settle: zoom(4))

        let movie = folder.url.appendingPathComponent("Upgrade modal flicker.mov")
        let moviePage = try ProofPage.render(.settings, size: CGSize(width: 1440, height: 900))
        try SyntheticMovie.make(movie, size: CGSize(width: 1440, height: 900), fps: 10, duration: 6.4) { context, _ in
            context.saveGState()
            context.translateBy(x: 0, y: 900)
            context.scaleBy(x: 1, y: -1)
            context.draw(moviePage, in: CGRect(x: 0, y: 0, width: 1440, height: 900))
            context.restoreGState()
        }
        var edits = VideoEdits()
        edits.addPin(at: 2.1, x: 0.5, y: 0.37, note: "Toggle column drifts right of the inputs.")
        edits.addRedaction(from: CGPoint(x: 0.3, y: 0.62), to: CGPoint(x: 0.55, y: 0.68))
        #expect(Markup(video: edits).save(for: movie))
        let video = VideoEditorModel(shot: Shot(url: movie))
        video.attach()
        defer { video.detach() }
        await video.load()
        video.seek(2.1)
        try await Task.sleep(for: .milliseconds(600))
        func zoomVideo(_ level: CGFloat) -> @MainActor () -> Void {
            { video.setZoom(level, around: CGPoint(x: video.viewSize.width * 0.5, y: video.viewSize.height * 0.45)) }
        }
        try await render(VideoEditorView(model: video, done: {}), "zoom-video-fit", CGSize(width: 1220, height: 760), output)
        try await render(VideoEditorView(model: video, done: {}), "zoom-video-zoomed", CGSize(width: 1220, height: 760), output,
                         settle: zoomVideo(3))
        video.zoomToFit()
        try await render(VideoEditorView(model: video, done: {}), "zoom-video-narrow-zoomed", CGSize(width: 720, height: 520), output,
                         settle: zoomVideo(2.5))
    }

    private func render<V: View>(_ view: V, _ name: String, _ size: CGSize, _ output: String,
                                 settle: @MainActor () -> Void = {}) async throws {
        for dark in [true, false] {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .environment(\.displayScale, 2).environment(\.controlActiveState, .key))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            defer { window.contentView = nil }
            host.setFrameSize(size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(400))
            host.layoutSubtreeIfNeeded()
            // Once the canvas has its size: zoom in, the way a pinch would.
            settle()
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
                pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = size
            host.cacheDisplay(in: host.bounds, to: rep)
            let dir = URL(fileURLWithPath: output).appendingPathComponent(dark ? "dark" : "light")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try #require(rep.representation(using: .png, properties: [:])).write(to: dir.appendingPathComponent(name + ".png"))
        }
    }
}

/// A Hands HUD piece floating over a window-like backdrop, the way it sits over another app.
private struct HandsProof<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        ZStack { FoveoTheme.canvas; content }
    }
}

/// The popover as it sits under the menu bar: on the popover's own frosted backdrop.
private struct MenuBarProof: View {
    let index: LibraryIndex
    let activity: InboxActivity
    var handsSession: HandsSession? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            (scheme == .dark ? Color(white: 0.1) : Color(white: 0.86))
            MenuBarPanel(index: index, store: ShotStore(), activity: activity, handsSession: handsSession, close: {}, send: { _ in })
                .background(scheme == .dark ? Color(white: 0.13) : Color(white: 0.96))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.white.opacity(scheme == .dark ? 0.11 : 0.5), lineWidth: 1))
                .shadow(color: .black.opacity(0.4), radius: 20, y: 10)
        }
    }
}

/// Small stand-in web pages to capture, so the renders show real-looking screenshots.
enum ProofPage {
    enum Kind { case checkout, settings, keys, overview }

    /// Where pins land on each page, in pixels.
    static func anchors(_ kind: Kind) -> [CGPoint] {
        switch kind {
        case .checkout: [CGPoint(x: 1040, y: 366), CGPoint(x: 884, y: 309), CGPoint(x: 1300, y: 468)]
        case .settings: [CGPoint(x: 720, y: 330), CGPoint(x: 1130, y: 600)]
        case .keys: [CGPoint(x: 880, y: 210)]
        case .overview: [CGPoint(x: 1100, y: 150), CGPoint(x: 700, y: 380)]
        }
    }

    @MainActor
    static func render(_ kind: Kind, size: CGSize) throws -> CGImage {
        let view = page(kind).frame(width: size.width, height: size.height).background(Color(red: 0.984, green: 0.98, blue: 0.973))
            .environment(\.colorScheme, .light)
        let host = NSHostingView(rootView: view)
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        // Exactly one pixel per point, like a 1440 × 900 capture.
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width),
            pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.cgImage)
    }

    @ViewBuilder
    private static func page(_ kind: Kind) -> some View {
        let ink = Color(red: 0.12, green: 0.12, blue: 0.13)
        let muted = Color(red: 0.54, green: 0.53, blue: 0.49)
        let line = Color(red: 0.91, green: 0.9, blue: 0.87)
        switch kind {
        case .checkout:
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 40) {
                    HStack(spacing: 10) {
                        Circle().fill(Color(red: 0.78, green: 0.43, blue: 0.29)).frame(width: 22)
                        Text("lumen").font(.system(size: 24, weight: .bold))
                    }
                    ForEach(["Shop", "Journal", "Stores", "Support"], id: \.self) { Text($0).foregroundStyle(muted) }
                    Spacer()
                    Circle().fill(ink).frame(width: 38).overlay(Text("2").foregroundStyle(.white).bold())
                }
                .font(.system(size: 17)).padding(.horizontal, 58).frame(height: 80).background(.white)
                line.frame(height: 1)
                HStack(alignment: .top, spacing: 48) {
                    VStack(alignment: .leading, spacing: 22) {
                        Text("Your order").font(.system(size: 34, weight: .bold))
                        ForEach(["Linen overshirt", "Stoneware mug, set of 2"], id: \.self) { name in
                            HStack(spacing: 22) {
                                RoundedRectangle(cornerRadius: 12).fill(Color(red: 0.9, green: 0.85, blue: 0.79)).frame(width: 90, height: 90)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(name).font(.system(size: 18, weight: .semibold))
                                    Text("Size M · Sand").foregroundStyle(muted)
                                }
                                Spacer()
                                Text(name.hasPrefix("Linen") ? "£34.00" : "£8.00").font(.system(size: 17, weight: .semibold))
                            }
                            line.frame(height: 1)
                        }
                        Text("Payment").font(.system(size: 21, weight: .bold)).padding(.top, 10)
                        RoundedRectangle(cornerRadius: 8).strokeBorder(line, lineWidth: 1.5).frame(height: 46)
                            .overlay(Text("4242 4242 4242 4242").font(.system(size: 16, design: .monospaced)).padding(.leading, 16), alignment: .leading)
                    }
                    .frame(width: 760)
                    VStack(alignment: .leading, spacing: 18) {
                        Text("Summary").font(.system(size: 20, weight: .bold))
                        ForEach(["Subtotal  £42.00", "Shipping  £6.00"], id: \.self) { Text($0).foregroundStyle(muted) }
                        line.frame(height: 1)
                        Text("Total    £48.00").font(.system(size: 19, weight: .bold))
                        RoundedRectangle(cornerRadius: 9).fill(ink).frame(width: 170, height: 52)
                            .overlay(Text("Pay £48.00 secu").foregroundStyle(.white).font(.system(size: 17, weight: .semibold)))
                        Text("Provider key").foregroundStyle(muted)
                        RoundedRectangle(cornerRadius: 6).fill(Color(red: 0.08, green: 0.08, blue: 0.09)).frame(height: 52)
                    }
                    .padding(30).frame(width: 470)
                    .background(.white, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(line))
                }
                .padding(58)
                Spacer()
            }
            .foregroundStyle(ink)
        case .settings, .keys, .overview:
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("orbit").font(.system(size: 22, weight: .bold)).padding(.bottom, 20)
                    ForEach(["General", "Members", "Billing", "Integrations", "API keys"], id: \.self) {
                        Text($0).foregroundStyle(muted)
                    }
                    Spacer()
                }
                .font(.system(size: 17)).padding(36).frame(width: 260, alignment: .leading)
                .background(Color(red: 0.95, green: 0.945, blue: 0.93))
                VStack(alignment: .leading, spacing: 28) {
                    Text(kind == .keys ? "API keys" : kind == .overview ? "Overview" : "Workspace settings")
                        .font(.system(size: 34, weight: .bold))
                    if kind == .overview {
                        HStack(alignment: .bottom, spacing: 18) {
                            ForEach(0..<12) { i in
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(i % 3 == 2 ? Color(red: 0.49, green: 0.55, blue: 0.43) : Color(red: 0.79, green: 0.82, blue: 0.75))
                                    .frame(height: CGFloat(120 + (i * 37) % 200))
                            }
                        }
                        .padding(30).frame(height: 420).background(.white, in: RoundedRectangle(cornerRadius: 14))
                    } else {
                        ForEach(0..<5) { i in
                            HStack {
                                Text(["Workspace name", "Default timezone", "Email digests", "Require two-factor", "Public profile"][i])
                                    .font(.system(size: 17, weight: .semibold)).frame(width: 280, alignment: .leading)
                                if kind == .keys {
                                    Text("sk_live_••••••••\(4210 + i)").font(.system(size: 16, design: .monospaced))
                                } else {
                                    RoundedRectangle(cornerRadius: 8).strokeBorder(line, lineWidth: 1.5).frame(width: 380, height: 42)
                                }
                                Spacer()
                            }
                            line.frame(height: 1)
                        }
                    }
                    Spacer()
                }
                .padding(56)
            }
            .foregroundStyle(ink)
        }
    }
}
