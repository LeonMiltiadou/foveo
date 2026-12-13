import SwiftUI
import Testing
@testable import FoveoKit

@MainActor
struct StudioTests {
    @Test func setupAndSettingsNavigation() {
        #expect(WelcomeStep.allCases == [.permission, .capture])
        #expect(WelcomeStep(permitted: false) == .permission)
        #expect(WelcomeStep(permitted: true) == .capture)
        #expect(SettingsSection(rawValue: "bridge") == .bridge)
        #expect(SettingsSection.allCases.map(\.title) == ["General", "AI & Chrome", "Library & Cleanup", "Shortcuts", "Advanced"])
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
        #expect(activity.title == "Connect AI…")
        activity.clients = ["Cursor"]
        #expect(activity.title == "Ready · Cursor")
        activity.destination = "https://ai.example.com"
        #expect(activity.title == "Connected · ai.example.com")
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
        #expect(names(.annotated) == [one.lastPathComponent])
        #expect(names(.starred, "atlas") == [one.lastPathComponent])
        #expect(names(.sent, "preview") == [two.lastPathComponent])
        #expect(names(.sent, "Atlas").isEmpty)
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
                   color: .sky, width: 5 * scale, text: note, number: number)
    }

    /// All pictures are synthetic, including the image inside the editor.
    private func sample(_ folder: TempFolder, _ i: Int) throws -> Shot {
        let titles = ["Weekly overview", "Reading list", "New members", "Subscriptions", "Monthly visits", "Activity"]
        let colors: [Color] = [.indigo, .teal, .orange, .blue, .pink, .purple]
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
                        RoundedRectangle(cornerRadius: 8).fill(colors[i].gradient)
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
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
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
        #expect(activity.recent.map(\.label) == ["Queued", "Read by Cursor", "Resolved"])
        setup.agents = ["Claude Desktop", "Cursor", "Claude Code", "Codex"]
        setup.enabled = ["Claude Desktop", "Cursor"]
        setup.activeAgents = ["Cursor"]
        #expect(setup.agentStatus("Claude Desktop") == "Restart Claude Desktop once to finish")
        #expect(setup.agentStatus("Cursor") == "Connected")
        let remote = BridgeSetup(saved: BridgeSettings.defaultURL)
        remote.remote = true
        remote.address = "https://studio.example.ts.net:8448"
        remote.discovery.machines = [
            NearbyMachine(address: try BridgeClient.endpoint(remote.address), network: "Tailscale"),
            NearbyMachine(address: try BridgeClient.endpoint("https://office.local:8448"), network: "Nearby")
        ]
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
        let card = ShotCard(shot: shot, store: store)
        #expect(NSHostingView(rootView: card).fittingSize == CGSize(width: Layout.cardW, height: Layout.cardH))
        let panel = MenuBarPanel(index: LibraryIndex(), store: store, activity: activity, close: {}, send: { _ in })
        #expect(NSHostingView(rootView: panel).fittingSize.width == 428)
        guard let dir = ProcessInfo.processInfo.environment["FOVEO_RENDERS"] else { return }

        func save<V: View>(_ view: V, _ name: String, _ size: CGSize, dark: Bool = false) async throws {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor)).environment(\.controlActiveState, .key))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            host.setFrameSize(size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(320))
            let rep = try bitmap(host, size)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            #expect(host.window?.isVisible != true)
        }

        for step in WelcomeStep.allCases {
            try await save(WelcomeView(permitted: step == .capture, login: false) {},
                           "setup-\(step.rawValue)", CGSize(width: 600, height: 520), dark: true)
        }
        for (name, state) in [("local", setup), ("remote", remote)] {
            let settings = SettingsContent(model: SettingsModel(), section: .constant(.bridge), setup: state)
            try await save(settings, "settings-bridge-\(name)", SettingsWindowController.size)
        }
        struct OverlayHost: NSViewRepresentable {
            let overlay: CaptureOverlayView
            func makeNSView(context: Context) -> CaptureOverlayView { overlay }
            func updateNSView(_ view: CaptureOverlayView, context: Context) {}
        }
        try await save(OverlayHost(overlay: overlay), "overlay", CGSize(width: 840, height: 530))
        let emptyEditor = EditorView(model: first, canvas: CanvasView(model: first), copy: {}, flatten: {},
                                     done: {}, activity: activity)
        try await save(emptyEditor, "pin-editor", CGSize(width: 1150, height: 655), dark: true)
        let index = LibraryIndex()
        let shots = [shot] + (try (1..<6).map { try sample(folder, $0) })
        index.show(shots.enumerated().map { i, shot in
            LibraryIndex.Item(url: shot.url, kind: .still, created: Date().addingTimeInterval(Double(-i * 3600)),
                              folder: i == 2 ? "Research" : i == 4 ? "Design" : nil, kept: i == 1, annotated: i == 0, sent: i == 2)
        })
        let menu = MenuBarPanel(index: index, store: store, activity: activity, close: {}, send: { _ in })
        try await save(menu, "menu", NSHostingView(rootView: menu).fittingSize, dark: true)
        let editor = EditorView(model: model, canvas: CanvasView(model: model), copy: {}, flatten: {}, done: {})
        try await save(editor, "editor", CGSize(width: 1150, height: 655), dark: true)
        try await save(editor, "compact", CGSize(width: 700, height: 430), dark: true)
        try await save(card, "stack",
                       CGSize(width: Layout.cardW, height: Layout.cardH), dark: true)
        store.restoreSaved(shots: shots.prefix(3).map(\.url), recent: [])
        try await save(StackView(store: store), "badge", CGSize(width: Layout.miniW + 40, height: Layout.miniH + 40), dark: true)
        try await save(SendPopover(session: session), "send", sendSize, dark: true)
        let offline = SendPopover.Session(shots: [shot]) { throw BridgeError.notPaired(local: false) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try await offline.copyAndQueue(in: LocalInboxStore(directory: folder.url.appendingPathComponent(".foveo")), board: board)
        let unpaired = SendPopover(session: offline)
        try await save(unpaired, "send-setup", NSHostingView(rootView: unpaired).fittingSize, dark: true)
        try await save(LibraryView(index: index, selection: [shot.url]), "library", LibraryWindowController.size)
        for section in SettingsSection.allCases {
            let settings = SettingsContent(model: SettingsModel(), section: .constant(section), setup: setup)
            try await save(settings, "settings-\(section.rawValue)", SettingsWindowController.size)
        }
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
        #expect(window.title == "Foveo Studio" && !window.isVisible)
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
        menu.addItem(MainMenu.settingsItem { state.navigate($0) })
        #expect(menu.items.first?.keyEquivalent == ",")
        menu.performActionForItem(at: 0)
        #expect(state.page == .settings && state.editor == nil)
        state.selectSection(.advanced)
        state.navigate(.settings, section: .bridge)
        #expect(state.section == .bridge)
        #expect(StudioState(defaults: preferences.defaults).section == .bridge)
        #expect(MainMenu.studioItem().keyEquivalent == "l")
        var closed = false
        let remote = MenuBarPanel(index: index, store: ShotStore(), close: { closed = true }, send: { _ in })
        var presented = false
        remote.openStudio { page in
            #expect(closed)
            presented = true
            if let page { state.navigate(page) }
        }
        #expect(presented && state.page == .settings && controller.window === window)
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
            let host = NSHostingView(rootView: view.frame(width: dimensions.width, height: dimensions.height)
                .environment(\.displayScale, 2).environment(\.controlActiveState, .key))
            host.appearance = NSAppearance(named: .darkAqua)
            host.setFrameSize(dimensions)
            let window = NSWindow(contentRect: host.bounds, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            defer { window.contentView = nil }
            host.layoutSubtreeIfNeeded()
            if output != nil { try await Task.sleep(for: .milliseconds(450)) }
            let rep = try bitmap(host, dimensions)
            #expect(!host.bounds.isEmpty && host.window?.isVisible != true)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            if let output {
                try data.write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
            }
            return data
        }

        func studio(_ name: String, compact: Bool = false) async throws -> Data {
            let view = StudioView(index: index, state: state, activity: activity, setup: setup)
            return try await render(view, name, compact ? CGSize(width: 900, height: 510) : size)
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
        #expect(activity.recent.map(\.label) == ["Queued", "Read by Cursor", "Resolved"])
        #expect(activity.openCount == 2)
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
        state.edit(shots[0])
        let editor = try await studio("editor")
        #expect(editor != grid)
        if output != nil { _ = try await studio("compact-editor", compact: true) }
        state.navigate(.settings, section: .bridge)
        let local = try await studio("local")
        setup.remote = true
        let studioMac = NearbyMachine(address: try BridgeClient.endpoint("https://studio.example.ts.net"),
                                      network: "Tailscale", supportsTailscalePair: true)
        let office = NearbyMachine(address: try BridgeClient.endpoint("https://office.local:8448"), network: "Nearby")
        setup.discovery.machines = [studioMac, office]
        let remote = try await studio("remote")
        #expect(local != remote)
        #expect(!setup.manualExpanded)
        await setup.connect(studioMac, pair: { _, _ in throw BridgeClient.TailscalePairError.unavailable },
                            save: { _, _ in Issue.record("Unexpected save") })
        let fallback = try await studio("remote-fallback")
        #expect(fallback != remote)
        if output != nil { _ = try await studio("remote-compact", compact: true) }
        setup.load(studioMac.address.absoluteString)
        setup.connected = true
        activity.destination = setup.saved
        #expect(activity.pillTitle == "Ready · studio")
        let connected = try await studio("remote-connected")
        #expect(connected != fallback && connected != remote)
        if output != nil {
            setup.manualExpanded = true
            setup.editAddress("")
            _ = try await studio("remote-address")
            for section in SettingsSection.allCases where section != .bridge {
                state.selectSection(section)
                _ = try await studio(section.rawValue, compact: true)
            }
            let menu = MenuBarPanel(index: index, store: ShotStore(), activity: activity, close: {}, send: { _ in })
            _ = try await render(menu, "remote-menu", NSHostingView(rootView: menu).fittingSize)
        }
    }
}
