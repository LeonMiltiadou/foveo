import SwiftUI
import Testing
@testable import FoveoKit

@MainActor
struct StudioTests {
    @Test func studioPaletteFollowsSystemAppearance() throws {
        func hex(_ color: NSColor, _ name: NSAppearance.Name) throws -> Int {
            let appearance = try #require(NSAppearance(named: name))
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
            let rgb = try #require(resolved)
            return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
                .reduce(0) { ($0 << 8) + Int(($1 * 255).rounded()) }
        }
        #expect(try hex(FoveoTheme.background, .aqua) == 0xFAF9F7)
        #expect(try hex(FoveoTheme.background, .darkAqua) == 0x0D0D0F)
        #expect(try hex(FoveoTheme.text, .aqua) == 0x141416)
        #expect(try hex(FoveoTheme.text, .darkAqua) == 0xF5F5F7)
        #expect(try hex(RGBA.coral.ns, .aqua) == 0xE0523C)
    }

    @Test func pinRendererUsesCoralAndAWhiteCollar() throws {
        let pin = Annotation(tool: .counter, points: [CGPoint(x: 64, y: 64)],
                             color: .coral, width: 15, number: 1)
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 128, pixelsHigh: 128,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        MarkupRenderer.draw(pin)
        let face = try #require(rep.colorAt(x: 33, y: 64)?.usingColorSpace(.sRGB))
        let collar = try #require(rep.colorAt(x: 20, y: 64)?.usingColorSpace(.sRGB))
        #expect(abs(face.redComponent - RGBA.coral.r) < 0.02)
        #expect(abs(face.greenComponent - RGBA.coral.g) < 0.02)
        #expect(abs(face.blueComponent - RGBA.coral.b) < 0.02)
        #expect(min(collar.redComponent, collar.greenComponent, collar.blueComponent) > 0.98)
    }

    @Test func setupAndSettingsNavigation() {
        #expect(WelcomeStep.allCases == [.intro, .permission])
        #expect(WelcomeStep(permitted: false) == .intro)
        #expect(WelcomeStep(permitted: true) == .permission)
        #expect(SettingsSection(stored: "bridge") == .connections)
        #expect(SettingsSection(stored: "connections") == .connections)
        #expect(SettingsSection(stored: "general") == .general)
        #expect(SettingsSection(stored: "library") == .library)
        #expect(SettingsSection(stored: "shortcuts") == .shortcuts)
        #expect(SettingsSection(stored: "about") == .about)
        #expect(SettingsSection(stored: "advanced") == .general)
        // Hands left Settings for its own place in the sidebar: an old saved Hands tab opens General.
        #expect(SettingsSection(stored: "hands") == .general)
        #expect(SettingsSection.allCases.map(\.title) == ["General", "Shortcuts", "Connections", "Library", "About"])
    }

    @Test func menuUsesNewestDistinctScreenshotsAndLiveStatus() throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let store = ShotStore()
        let items = try (0..<6).map { i in
            LibraryIndex.Item(url: try folder.file("\(i).png"), kind: .still,
                              created: Date(timeIntervalSince1970: Double(6 - i)), folder: nil)
        }
        store.add(items[0].url, created: items[0].created)
        store.add(items[5].url, created: .distantFuture)
        let recent = MenuBarPanel.recent(items, stack: store.shots)
        #expect(recent.map(\.name) == ["5", "0", "1", "2"])
        #expect(MenuBarPanel.recent([], stack: []).isEmpty)
        let activity = InboxActivity()
        activity.online = true
        #expect(activity.title == "Connect an agent")
        activity.clients = ["Cursor"]
        #expect(activity.title == "Hub active · Cursor")
        activity.destination = "https://ai.example.com"
        #expect(activity.title == "Hub active · ai.example.com")
        StatusMenu(store: store).clicked(NSStatusBarButton())
        #expect(Outside.blocked.last == "menubar-panel")
    }

    @Test func libraryFiltersUsePersistentMetadata() throws {
        let folder = try TempFolder()
        let one = try folder.file("Screenshot Atlas.png")
        let two = try folder.file("Screenshot Garden.png")
        Usage.setKeep(one, true)
        Usage.used(one, how: "copy")
        Usage.used(two, how: "send-to-ai")
        Usage.used(two, how: "copy")
        Usage.noteSource(.init(app: "Preview", window: "Brochure"), for: two)
        #expect(Markup(items: [pin(1, "Title")]).save(for: one))
        let items = LibraryIndex.scan(roots: [folder.url], libraryRoot: folder.url, saveFolder: folder.url,
                                      usedDays: 3, untouchedDays: 14)
        func names(_ filter: LibraryFilter, _ query: String = "") -> [String] {
            items.filter { filter.matches($0, query: query) }.map(\.url.lastPathComponent)
        }
        #expect(LibraryFilter.pills == [.all, .screenshots, .videos, .pinned])
        #expect(names(.all).count == 2)
        #expect(names(.all, "preview") == [two.lastPathComponent])
        #expect(names(.starred, "atlas") == [one.lastPathComponent])
        #expect(names(.starred, "preview").isEmpty)
        let item = LibraryIndex.Item(url: two, kind: .still, created: Date(), folder: "Art/Maps")
        #expect(LibraryFilter.folder("Art").matches(item, query: "maps"))
        #expect(!LibraryFilter.folder("A").matches(item, query: ""))
    }

    @Test func pinEditsUndoAndRenumber() throws {
        let folder = try TempFolder()
        let shot = try sample(folder, 0)
        let model = try #require(EditorModel(shot: shot))
        #expect(Tool.counter.key == "p")
        #expect(model.showsPins)
        model.showsPins = false
        let id = try #require(model.markup.pins.first?.id)
        model.selectPin(id)
        #expect(model.showsPins && model.selected?.number == 1)
        model.updateNote(id, text: "Change")
        model.updateNote(id, text: "Change colour")
        model.endNoteEdit()
        #expect(model.selected?.text == "Change colour")
        model.undo()
        #expect(model.markup.pins.first?.text == shot.markup?.pins.first?.text)
        model.selectPin(id)
        model.deleteSelection()
        #expect(model.markup.pins.map(\.number) == [1])
        model.undo()
        #expect(model.markup.pins.map(\.number) == [1, 2])
    }

    @Test func editorShortcutsChoosePinAndSendWithoutClosing() throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let model = try #require(EditorModel(shot: sample(folder, 0)))
        let canvas = CanvasView(model: model)
        var closed = false
        canvas.onDone = { closed = true }
        func press(_ key: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                                       timestamp: 0, windowNumber: 0, context: nil, characters: key,
                                                       charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
            canvas.keyDown(with: event)
        }
        try press("p", 35, [])
        #expect(model.tool == .counter)
        try press("\r", KeyCode.returnKey, .command)
        #expect(Outside.blocked.last == "send-to-ai")
        #expect(!closed && !model.sending)
        try press("\r", KeyCode.returnKey, [])
        #expect(closed)
    }

    private func pin(_ number: Int, _ note: String, scale: CGFloat = 1) -> Annotation {
        Annotation(tool: .counter, points: [CGPoint(x: (number == 1 ? 348 : 634) * scale, y: (number == 1 ? 121 : 338) * scale)],
                   color: .coral, width: 5 * scale, text: note, number: number)
    }

    /// All pictures are synthetic, including the image inside the editor.
    private func sample(_ folder: TempFolder, _ i: Int) throws -> Shot {
        let titles = ["Weekly overview", "Reading list", "New members", "Subscriptions", "Monthly visits", "Activity"]
        let colors: [Color] = [
            Color(red: 0.28, green: 0.42, blue: 0.52), Color(red: 0.31, green: 0.50, blue: 0.46),
            Color(red: 0.72, green: 0.46, blue: 0.32), Color(red: 0.42, green: 0.43, blue: 0.60),
            Color(red: 0.70, green: 0.40, blue: 0.43), Color(red: 0.45, green: 0.49, blue: 0.35)
        ]
        let view = VStack(alignment: .leading, spacing: 20) {
            HStack {
                Image(systemName: "chart.bar.fill").foregroundStyle(colors[i])
                Text("Atlas").bold()
                Spacer()
                Text("Overview      Trends      Reports").foregroundStyle(.secondary)
            }.font(.system(size: 17))
            Divider()
            Text(titles[i]).font(.system(size: 35, weight: .bold))
            HStack {
                Text("\(1284 + i * 71)").font(.system(size: 48, weight: .medium)).monospacedDigit()
                Text("+\(18 + i)%").foregroundStyle(.green).font(.title2)
            }
            HStack(alignment: .bottom, spacing: 20) {
                ForEach(0..<7) { day in
                    VStack {
                        RoundedRectangle(cornerRadius: 8).fill(colors[i])
                            .frame(height: CGFloat([83, 122, 75, 146, 174, 120, 162][(day + i) % 7]))
                        Text(["Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"][day]).font(.title3)
                    }
                }
            }
            .padding(28).background(colors[i].opacity(0.09), in: RoundedRectangle(cornerRadius: 18))
        }
        .padding(38).frame(width: 840, height: 530).background(.white).environment(\.colorScheme, .light)
        let image = try bitmap(NSHostingView(rootView: view), CGSize(width: 840, height: 530))
        let url = folder.url.appendingPathComponent(titles[i] + ".png")
        let scale = CGFloat(image.pixelsWide) / 840
        try ImageFile.writePNG(try #require(image.cgImage), to: url, pixelScale: scale)
        if i == 0 {
            let markup = Markup(items: [pin(1, "Show the date range beside the title.", scale: scale),
                                         pin(2, "Highlight the weekend bars.", scale: scale)])
            #expect(markup.save(for: url))
        }
        return Shot(url: url)
    }

    private func bitmap(_ host: NSView, _ size: CGSize) throws -> NSBitmapImageRep {
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    /// Mount native subviews in a real window without ordering it on screen.
    @discardableResult
    private func snapshot<V: View>(_ view: V, _ name: String, _ size: CGSize, output: String?) async throws -> Data {
        var first: Data?
        for dark in [false, true] {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .environment(\.displayScale, 2).environment(\.controlActiveState, .key))
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            if output != nil { try await Task.sleep(for: .milliseconds(320)) }
            let rep = try bitmap(host, size)
            #expect(!window.isVisible && rep.pixelsWide == Int(size.width * 2))
            let data = try #require(rep.representation(using: .png, properties: [:]))
            if let output {
                let dir = URL(fileURLWithPath: output).appendingPathComponent(dark ? "dark" : "light")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: dir.appendingPathComponent(name + ".png"))
            }
            if let first { #expect(first != data, "Appearance did not change for \(name)") }
            else { first = data }
        }
        return try #require(first)
    }

    @Test func studioSurfaces() async throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let shot = try sample(folder, 0)
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.connected = true
        setup.status = "Ready on this Mac"
        setup.agents = ["Claude Code", "Codex", "Cursor", "Gemini"]
        setup.enabled = ["Claude Code", "Cursor"]
        let model = try #require(EditorModel(shot: shot))
        model.tool = .counter
        model.selection = model.markup.pins.first?.id
        let store = ShotStore()
        let session = SendPopover.Session(shots: [shot]) {
            try BridgeClient(url: BridgeClient.endpoint(BridgeSettings.defaultURL), manualToken: UUID().uuidString)
        }
        session.state = .connected([])
        #expect(session.pinCount == 2)
        let sendSize = NSHostingView(rootView: SendPopover(session: session)).fittingSize
        #expect(sendSize.width == 348)
        let activity = InboxActivity()
        activity.online = true
        activity.clients = ["Cursor"]
        activity.recent = [BatchSummary.Status.queued, .read, .resolved].enumerated().map { i, status in
            BatchSummary(batchId: "#\(18 - i)", status: status, readBy: i == 0 ? nil : "Cursor",
                         readAt: nil, prompt: "Review this capture", pinCount: i + 1, createdAt: Date().ISO8601Format())
        }
        #expect(activity.recent.map(\.label) == ["Queued", "Reading", "Resolved"])
        #expect(activity.recent.map(\.reader) == [nil, "Cursor", "Cursor"])
        setup.agents = ["Claude Desktop", "Cursor", "Claude Code", "Codex"]
        setup.enabled = ["Claude Desktop", "Cursor"]
        setup.activeAgents = ["Cursor"]
        #expect(setup.agentStatus("Claude Desktop") == "Restart Claude Desktop once to finish")
        #expect(setup.agentStatus("Cursor") == "Connected")
        let blank = try sample(folder, 1)
        let first = try #require(EditorModel(shot: blank))
        #expect(first.showsPins)
        first.startPinning()
        #expect(first.showsPins && first.markup.pins.isEmpty && first.tool == .counter)
        let controller = CaptureController()
        let frozen = FrozenScreen(screen: try #require(NSScreen.main), image: first.base)
        let overlay = CaptureOverlayView(frozen: frozen, windows: [], mode: .area, controller: controller)
        let tab = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: KeyCode.tab))
        overlay.keyDown(with: tab)
        #expect(controller.pinOnCapture)
        #expect(overlay.chooseHUD(at: CGPoint(x: overlay.hudFrame.midX, y: overlay.hudFrame.midY)))
        #expect(!controller.pinOnCapture)
        controller.setPin(true)
        overlay.setFrameSize(CGSize(width: 840, height: 530))
        overlay.layoutSubtreeIfNeeded()
        let frost = try #require(overlay.subviews.compactMap { $0 as? NSVisualEffectView }.first)
        #expect(frost.frame == overlay.hudFrame)
        #expect(frost.hitTest(CGPoint(x: frost.frame.midX, y: frost.frame.midY)) == nil)
        let card = ShotCard(shot: shot, store: store)
        #expect(NSHostingView(rootView: card).fittingSize == CGSize(width: Layout.cardW, height: Layout.cardH))
        let panel = MenuBarPanel(index: LibraryIndex(), store: store, activity: activity, close: {}, send: { _ in })
        let panelSize = NSHostingView(rootView: panel).fittingSize
        #expect(panelSize.width == MenuBarPanel.width)
        #expect(panelSize.height < 420)
        guard let dir = ProcessInfo.processInfo.environment["FOVEO_RENDERS"] else { return }

        func save<V: View>(_ view: V, _ name: String, _ size: CGSize) async throws {
            try await snapshot(view, name, size, output: dir)
        }

        for step in WelcomeStep.allCases {
            try await save(WelcomeView(permitted: step == .permission, login: false) {},
                           "setup-\(step.rawValue)", WelcomeWindow.size)
        }
        struct OverlayHost: NSViewRepresentable {
            let overlay: CaptureOverlayView
            func makeNSView(context: Context) -> CaptureOverlayView { overlay }
            func updateNSView(_ view: CaptureOverlayView, context: Context) {}
        }
        try await save(OverlayHost(overlay: overlay), "overlay", CGSize(width: 840, height: 530))
        let emptyEditor = EditorView(model: first, canvas: CanvasView(model: first), copy: {},
                                     done: {}, activity: activity)
        try await save(emptyEditor, "pin-editor", CGSize(width: 1150, height: 655))
        let index = LibraryIndex()
        let shots = [shot] + (try (1..<6).map { try sample(folder, $0) })
        index.show(shots.enumerated().map { i, shot in
            LibraryIndex.Item(url: shot.url, kind: .still, created: Date().addingTimeInterval(Double(-i * 3600)),
                              folder: i == 2 ? "Research" : i == 4 ? "Design" : nil, kept: i == 1, annotated: i == 0, sent: i == 2)
        })
        let menu = MenuBarPanel(index: index, store: store, activity: activity, close: {}, send: { _ in })
        try await save(menu, "menu", NSHostingView(rootView: menu).fittingSize)
        let editor = EditorView(model: model, canvas: CanvasView(model: model), copy: {}, done: {}, activity: activity)
        try await save(editor, "standalone", CGSize(width: 1150, height: 655))
        try await save(editor, "standalone-compact", CGSize(width: 700, height: 430))
        if let pin = model.markup.pins.first {
            editor.canvas.beginEditing(pin.id, isNew: false)
            try await save(editor, "note", CGSize(width: 1150, height: 655))
            editor.canvas.commitText()
        }
        model.tool = .arrow
        try await save(editor, "drawing", CGSize(width: 1150, height: 655))
        try await save(card, "stack",
                       CGSize(width: Layout.cardW, height: Layout.cardH))
        try await save(ShotCard(shot: shot, store: store, hovering: true), "stack-hover",
                       CGSize(width: Layout.cardW, height: Layout.cardH))
        store.restoreSaved(shots: shots.prefix(3).map(\.url), recent: [])
        try await save(StackView(store: store), "badge", CGSize(width: Layout.miniW + 40, height: Layout.miniH + 40))
        store.setMinimized(false, reason: "preview")
        try await save(StackView(store: store), "collapsed",
                       Layout.panelSize(count: 3, expanded: false, minimized: false, maxList: store.maxListHeight))
        store.maxListHeight = 720
        store.toggleExpanded()
        try await save(StackView(store: store), "expanded",
                       Layout.panelSize(count: 3, expanded: true, minimized: false, maxList: store.maxListHeight))
        try await save(SendPopover(session: session), "send", sendSize)
        let offline = SendPopover.Session(shots: [shot]) { throw BridgeError.notPaired(local: false) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await offline.copyAndQueue(in: LocalInboxStore(directory: folder.url.appendingPathComponent(".foveo")), board: board)
        let unpaired = SendPopover(session: offline)
        try await save(unpaired, "send-setup", NSHostingView(rootView: unpaired).fittingSize)
    }
}

extension StudioTests {
    @Test func studioNavigationAndShortcuts() throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let shot = try sample(folder, 0)
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let state = StudioState(defaults: preferences.defaults)
        let index = LibraryIndex()
        let controller = FoveoStudioWindow(state: state, index: index)
        let window = try #require(controller.window)
        #expect(window.title == "Foveo" && !window.isVisible)
        #expect(state.page == .captures(.all))
        state.navigate(.inbox)
        #expect(state.page == .inbox)
        state.edit(shot)
        let canvas = try #require(state.editor)
        #expect(canvas.model.tool == .counter && canvas.model.showsPins)
        let first = try #require(canvas.model.markup.pins.first)
        canvas.model.updateNote(first.id, text: "Keep this note")
        let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "\u{1b}",
            charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: KeyCode.escape))
        window.sendEvent(escape)
        #expect(state.editor == nil && state.page == .inbox)
        #expect(Markup.load(for: shot.url)?.pins.first?.text == "Keep this note")
        state.navigate(.captures(.starred))
        state.query = "weekly"
        state.edit(shot)
        state.editor?.onDone()
        #expect(state.page == .captures(.starred) && state.query == "weekly")
        state.edit(shot)
        let menu = NSMenu()
        var openedSettings = false
        menu.addItem(MainMenu.settingsItem { openedSettings = true })
        #expect(menu.items.first?.keyEquivalent == ",")
        menu.performActionForItem(at: 0)
        #expect(openedSettings)
        #expect(MainMenu.studioItem().title == "Open Foveo")
        state.navigate(.inbox)
        #expect(state.page == .inbox && state.editor == nil)
        #expect(MainMenu.studioItem().keyEquivalent == "l")
        var closed = false
        let remote = MenuBarPanel(index: index, store: ShotStore(), close: { closed = true }, send: { _ in })
        var presented = false
        remote.openStudio { page in
            #expect(closed)
            presented = true
            if let page { state.navigate(page) }
        }
        #expect(presented && state.page == .inbox && controller.window === window)
        #expect(!window.isVisible)
    }

    @Test func receiptHistoryIsIndependentForEachInbox() throws {
        let folder = try TempFolder()
        let url = try folder.file("Capture.png")
        let local = BridgeSettings.defaultURL
        let remote = "https://studio.example.com"
        Usage.setKeep(url, true)
        Usage.used(url, how: "send-to-ai", receipt: Usage.receiptKey("#1", destination: local))
        for number in 1...21 {
            Usage.used(url, how: "send-to-ai", receipt: Usage.receiptKey("#\(number)", destination: remote))
        }
        let items = LibraryIndex.scan(roots: [folder.url], libraryRoot: folder.url, saveFolder: folder.url,
                                      usedDays: 3, untouchedDays: 14)
        #expect(items.first?.kept == true)
        let activity = InboxActivity()
        func linked(_ number: Int) -> Bool {
            let batch = BatchSummary(batchId: "#\(number)", status: .queued, readBy: nil, readAt: nil,
                                     prompt: "Review", pinCount: 0, createdAt: Date().ISO8601Format())
            return !activity.captures(for: batch, in: items).isEmpty
        }
        #expect(linked(1))
        #expect(!linked(2))
        activity.destination = remote
        #expect(!linked(1))
        #expect(linked(2) && linked(21))
    }

    @Test func unifiedStudioSurfaces() async throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let index = LibraryIndex()
        let activity = InboxActivity()
        activity.online = true
        activity.clients = ["Claude Code", "Cursor"]
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let state = StudioState(defaults: preferences.defaults)
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.connected = true
        setup.status = "Ready on this Mac"
        setup.agents = ["Claude Desktop", "Cursor", "Claude Code", "Codex"]
        setup.enabled = ["Claude Code", "Cursor"]
        setup.activeAgents = setup.enabled
        let size = FoveoStudioWindow.size
        let output = ProcessInfo.processInfo.environment["FOVEO_STUDIO_RENDERS"]

        func render<V: View>(_ view: V, _ name: String, _ dimensions: CGSize) async throws -> Data {
            try await snapshot(view, name, dimensions, output: output)
        }

        func studio(_ name: String, compact: Bool = false) async throws -> Data {
            let view = StudioView(index: index, state: state, activity: activity, setup: setup)
            return try await render(view, name, compact ? CGSize(width: 900, height: 510) : size)
        }

        func settings(_ name: String, _ section: SettingsSection = .connections) async throws -> Data {
            // Tall enough to show the expanded manual form without scrolling.
            let view = SettingsContent(model: SettingsModel(), section: section, setup: setup)
            return try await render(view, name, CGSize(width: StudioPaneLayout.paneSize.width, height: 900))
        }
        let empty = try await studio("empty")
        state.navigate(.inbox)
        let emptyInbox = try await studio("empty-inbox")
        #expect(empty != emptyInbox)
        let shots = try (0..<6).map { try sample(folder, $0) }
        let store = LocalInboxStore(directory: folder.url.appendingPathComponent(".foveo"))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for shot in [shots[2], shots[1], shots[0]] {
            let send = SendPopover.Session(shots: [shot]) { throw BridgeError.unreachable }
            try await send.copyAndQueue(in: store, board: board)
        }
        try store.markRead(batchIDs: ["#2"], by: "cursor-ide")
        _ = try store.resolve(["batchId": "#1"])
        await activity.refreshReceipts {
            try JSONDecoder().decode([BatchSummary].self, from: JSONSerialization.data(withJSONObject: store.read().summaries))
        }
        #expect(activity.recent.map(\.label) == ["Queued", "Reading", "Resolved"])
        #expect(activity.openCount == 2)
        #expect(activity.recent.first?.prompt == "Check Foveo batch #3 (get_pins).")
        Usage.setKeep(shots[1].url, true)
        index.show(LibraryIndex.scan(roots: [folder.url], libraryRoot: folder.url, saveFolder: folder.url,
                                     usedDays: 3, untouchedDays: 14))
        let queued = try #require(activity.recent.first)
        let originals = activity.captures(for: queued, in: index.items)
        #expect(originals.map { $0.url.resolvingSymlinksInPath() } == [shots[0].url.resolvingSymlinksInPath()])
        activity.destination = BridgeSettings.defaultURL + "/"
        #expect(activity.captures(for: queued, in: index.items) == originals)
        activity.destination = "https://studio.example.com"
        #expect(activity.captures(for: queued, in: index.items).isEmpty)
        activity.destination = BridgeSettings.defaultURL
        let inbox = try await studio("inbox")
        #expect(inbox != emptyInbox)
        state.navigate(.captures(.all))
        let grid = try await studio("captures")
        #expect(grid != empty)
        index.show(index.items.map { item in
            var copy = item
            copy.kept = false
            return copy
        })
        state.navigate(.captures(.starred))
        let emptyStarred = try await studio("empty-starred")
        #expect(emptyStarred != empty && emptyStarred != grid)
        state.navigate(.inbox)
        state.inboxSelectedID = "#1"
        let resolvedInbox = try await studio("inbox-resolved")
        #expect(resolvedInbox != inbox && resolvedInbox != emptyInbox)
        state.inboxSelectedID = nil
        state.navigate(.captures(.all))
        state.query = "no-such-capture"
        let emptySearch = try await studio("empty-search")
        #expect(emptySearch != emptyStarred)
        state.query = ""
        index.show(LibraryIndex.scan(roots: [folder.url], libraryRoot: folder.url, saveFolder: folder.url,
                                     usedDays: 3, untouchedDays: 14))
        try expectStudioHeadersPinnedAtTop(shots: shots, defaults: preferences.defaults)
        if output != nil {
            let selected = StudioView(index: index, selection: Set(index.items.prefix(2).map(\.url)), state: state, activity: activity)
            let selection = try await render(selected, "selection", size)
            #expect(selection != grid)
        }
        state.edit(shots[1])
        let emptyPinsEditor = try await studio("editor-empty-pins")
        #expect(emptyPinsEditor != grid)
        state.edit(shots[0])
        let editor = try await studio("editor")
        #expect(editor != grid && editor != emptyPinsEditor)
        if output != nil {
            _ = try await studio("compact-editor", compact: true)
            state.editor?.model.tool = .arrow
            _ = try await studio("editor-arrow")
        }
        let studioMac = NearbyMachine(address: try BridgeClient.endpoint("https://studio.example.ts.net"),
                                      network: "Tailscale", supportsTailscalePair: true)
        let office = NearbyMachine(address: try BridgeClient.endpoint("https://office.local:8443"), network: "Nearby")
        setup.discovery.machines = [studioMac, office]
        let local = try await settings("connections-local")
        #expect(!setup.manualExpanded)
        await setup.connect(studioMac, pair: { _, _ in throw BridgeClient.TailscalePairError.unavailable },
                            save: { _, _ in Issue.record("Unexpected save") })
        let fallback = try await settings("connections-manual")
        #expect(fallback != local)
        #expect(setup.manualExpanded)
        setup.load(studioMac.address.absoluteString)
        setup.connected = true
        activity.destination = setup.saved
        #expect(activity.connectionTitle == "Hub active · studio")
        let connected = try await settings("connections-remote")
        #expect(connected != fallback && connected != local)
        if output != nil {
            for section in SettingsSection.allCases where section != .connections {
                _ = try await settings("settings-\(section.rawValue)", section)
            }
            let queuedMenu = MenuBarPanel(index: index, store: ShotStore(), activity: activity, close: {}, send: { _ in })
            _ = try await render(queuedMenu, "menu-queued", NSHostingView(rootView: queuedMenu).fittingSize)
            let idleActivity = InboxActivity()
            idleActivity.online = true
            idleActivity.destination = setup.saved
            idleActivity.clients = ["Claude Code"]
            let idleMenu = MenuBarPanel(index: index, store: ShotStore(), activity: idleActivity, close: {}, send: { _ in })
            _ = try await render(idleMenu, "menu-idle", NSHostingView(rootView: idleMenu).fittingSize)
            let emptyActivity = InboxActivity()
            let emptyMenu = MenuBarPanel(index: LibraryIndex(), store: ShotStore(), activity: emptyActivity, close: {}, send: { _ in })
            _ = try await render(emptyMenu, "menu-empty", NSHostingView(rootView: emptyMenu).fittingSize)
        }
    }

    private func expectStudioHeadersPinnedAtTop(shots: [Shot], defaults: UserDefaults) throws {
        let size = FoveoStudioWindow.size
        let plainItem = LibraryIndex.Item(url: shots[3].url, kind: .still, created: Date(), folder: nil)
        let batch = BatchSummary(batchId: "#1", status: .queued, readBy: nil, readAt: nil,
                                 prompt: "Review", pinCount: 1, createdAt: Date().ISO8601Format())

        func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent)
        }

        func countContrast(in rep: NSBitmapImageRep, rect: CGRect, background: NSColor, threshold: CGFloat = 0.08) -> Int {
            var hits = 0
            for py in stride(from: Int(rect.minY * 2), to: Int(rect.maxY * 2), by: 2) {
                for px in stride(from: Int(rect.minX * 2), to: Int(rect.maxX * 2), by: 2) {
                    if let pixel = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB),
                       distance(pixel, background) > threshold {
                        hits += 1
                    }
                }
            }
            return hits
        }

        /// Pixels that differ from their neighbour 2pt to the right or below: text and shapes, never a smooth glow.
        /// Reads raw channel values: converting each sample to an NSColor made this check dominate the suite on CI.
        func countEdges(in rep: NSBitmapImageRep, rect: CGRect, threshold: CGFloat) -> Int {
            var hits = 0
            var a = [Int](repeating: 0, count: 4), b = a
            func differs(_ x: Int, _ y: Int, _ nx: Int, _ ny: Int) -> Bool {
                guard nx < rep.pixelsWide, ny < rep.pixelsHigh else { return false }
                rep.getPixel(&a, atX: x, y: y)
                rep.getPixel(&b, atX: nx, y: ny)
                return CGFloat((0..<3).reduce(0) { $0 + abs(a[$1] - b[$1]) }) / 255 > threshold
            }
            for py in stride(from: Int(rect.minY * 2), to: Int(rect.maxY * 2), by: 2) {
                for px in stride(from: Int(rect.minX * 2), to: Int(rect.maxX * 2), by: 2)
                    where differs(px, py, px + 4, py) || differs(px, py, px, py + 4) {
                    hits += 1
                }
            }
            return hits
        }

        func checkCase(_ label: String, configure: (LibraryIndex, StudioState, InboxActivity, BridgeSetup) -> Void,
                       emptyCapturesBody: Bool = false) throws {
            for dark in [false, true] {
                let index = LibraryIndex()
                let state = StudioState(defaults: defaults)
                let activity = InboxActivity()
                let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
                configure(index, state, activity, setup)
                let appearance = try #require(NSAppearance(named: dark ? .darkAqua : .aqua))
                var bg: NSColor?
                appearance.performAsCurrentDrawingAppearance { bg = MacChrome.windowNS.usingColorSpace(.sRGB) }
                let background = try #require(bg)
                let host = NSHostingView(rootView: StudioView(index: index, state: state, activity: activity, setup: setup)
                    .frame(width: size.width, height: size.height)
                    .environment(\.displayScale, 2).environment(\.controlActiveState, .key))
                let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                                      backing: .buffered, defer: false)
                window.appearance = appearance
                window.contentView = host
                defer { window.contentView = nil }
                host.layoutSubtreeIfNeeded()
                let rep = try bitmap(host, size)
                let mode = dark ? "dark" : "light"
                let titleHits = countContrast(in: rep, rect: CGRect(x: 240, y: 12, width: 240, height: 44),
                                              background: background, threshold: 0.2)
                #expect(titleHits > 20, "Header title drifted away from top in \(label) (\(mode)): \(titleHits) ink pixels")
                if emptyCapturesBody {
                    let searchHits = countContrast(in: rep, rect: CGRect(x: 860, y: 14, width: 236, height: 40),
                                                   background: background, threshold: 0.01)
                    #expect(searchHits > 30, "Search bar drifted away from top in \(label) (\(mode)): \(searchHits) pixels")
                    let upperGapHits = countEdges(in: rep, rect: CGRect(x: 240, y: 100, width: 860, height: 110), threshold: 0.03)
                    #expect(upperGapHits == 0, "Unexpected content in upper empty space in \(label) (\(mode)): \(upperGapHits) pixels")
                    let centerEmptyHits = countContrast(in: rep, rect: CGRect(x: 450, y: 290, width: 440, height: 210),
                                                        background: background, threshold: 0.15)
                    #expect(centerEmptyHits > 40, "Empty state missing from center body in \(label) (\(mode)): \(centerEmptyHits) pixels")
                }
            }
        }

        for filter in [LibraryFilter.starred, .folder("Design")] {
            try checkCase("empty-\(filter.title)", configure: { index, state, _, _ in
                index.show([plainItem])
                state.navigate(.captures(filter))
            }, emptyCapturesBody: true)
        }
        try checkCase("empty-search", configure: { index, state, _, _ in
            index.show([plainItem])
            state.navigate(.captures(.all))
            state.query = "no-such-capture"
        }, emptyCapturesBody: true)
        try checkCase("empty-all", configure: { _, state, _, _ in
            state.navigate(.captures(.all))
        })
        try checkCase("populated-all", configure: { index, state, _, _ in
            index.show([plainItem])
            state.navigate(.captures(.all))
        })
        try checkCase("inbox-empty", configure: { _, state, _, _ in
            state.navigate(.inbox)
        })
        try checkCase("inbox-unavailable-empty", configure: { _, state, activity, _ in
            activity.receiptsUnavailable = true
            state.navigate(.inbox)
        })
        try checkCase("inbox-unavailable-populated", configure: { _, state, activity, _ in
            activity.receiptsUnavailable = true
            activity.recent = [batch]
            state.navigate(.inbox)
        })
        try checkCase("inbox-populated", configure: { _, state, activity, _ in
            activity.recent = [batch]
            state.navigate(.inbox)
        })
    }
}
