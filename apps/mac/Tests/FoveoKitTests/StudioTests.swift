import SwiftUI
import Testing
@testable import FoveoKit

@MainActor
struct StudioTests {
    @Test func setupAndSettingsNavigation() {
        #expect(WelcomeStep.welcome.previous == nil)
        #expect(WelcomeStep.welcome.next?.next == .ready)
        #expect(WelcomeStep.ready.previous == .connect)
        #expect(WelcomeStep.ready.next == nil)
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
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        #expect(MenuBarPanel.status(setup) == "Connect AI →")
        setup.connected = true
        setup.agents = ["Claude Code", "Cursor"]
        setup.enabled = ["Cursor"]
        #expect(MenuBarPanel.status(setup) == "Ready · Cursor")
        setup.load("https://ai.example.com")
        setup.connected = true
        #expect(MenuBarPanel.status(setup) == "Connected · ai.example.com")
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
        let allApps = BridgeSetup(saved: BridgeSettings.defaultURL)
        allApps.agents = AgentConnector.Agent.allCases.map(\.rawValue)
        allApps.status = "Ready on this Mac"
        allApps.connected = true
        let guide = WelcomeView(permitted: true, login: false, setup: allApps, step: .connect) { _ in }
        #expect(NSHostingView(rootView: guide.frame(width: 600)).fittingSize.height <= 520)
        let remote = BridgeSetup(saved: "https://ai.example.com")
        remote.status = "Connected · 2 live targets"
        remote.connected = true
        let pairing = WelcomeView(permitted: true, login: false, setup: remote, step: .connect) { _ in }
        #expect(NSHostingView(rootView: pairing.frame(width: 600)).fittingSize.height <= 520)
        let preview = BridgeSetup(saved: remote.saved)
        preview.remote = false
        preview.agents = allApps.agents
        preview.enabled = setup.enabled
        preview.status = setup.status
        preview.connected = true
        let switching = WelcomeView(permitted: true, login: false, setup: preview, step: .connect) { _ in }
        #expect(NSHostingView(rootView: switching.frame(width: 600)).fittingSize.height <= 520)
        guard let dir = ProcessInfo.processInfo.environment["FOVEO_RENDERS"] else { return }

        func save<V: View>(_ view: V, _ name: String, _ size: CGSize, dark: Bool = false) async throws {
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
                .background(Color(nsColor: .windowBackgroundColor)).environment(\.controlActiveState, .key))
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            // Native lists need a window for layout. It is never ordered onto a screen.
            let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless,
                                  backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.contentView = nil }
            host.setFrameSize(size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(320))
            let rep = try bitmap(host, size)
            let data = try #require(rep.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            #expect(host.window?.isVisible != true)
        }

        for step in WelcomeStep.allCases {
            try await save(WelcomeView(permitted: false, login: false, setup: setup, step: step) { _ in },
                           "setup-\(step.rawValue)", CGSize(width: 600, height: 520), dark: true)
        }
        try await save(guide, "setup-all", CGSize(width: 600, height: 520), dark: true)
        try await save(pairing, "setup-pair", CGSize(width: 600, height: 520), dark: true)
        try await save(switching, "setup-switch", CGSize(width: 600, height: 520), dark: true)
        for (name, model) in [("local", preview), ("remote", remote)] {
            let settings = SettingsContent(model: SettingsModel(), section: .constant(.bridge), setup: model)
            try await save(settings, "settings-bridge-\(name)", SettingsWindowController.size)
        }
        let index = LibraryIndex()
        let shots = [shot] + (try (1..<6).map { try sample(folder, $0) })
        index.show(shots.enumerated().map { i, shot in
            LibraryIndex.Item(url: shot.url, kind: .still, created: Date().addingTimeInterval(Double(-i * 3600)),
                              folder: i == 2 ? "Research" : i == 4 ? "Design" : nil, kept: i == 1, annotated: i == 0, sent: i == 2)
        })
        let panel = MenuBarPanel(index: index, store: store, setup: setup, close: {}, send: { _ in })
        try await save(panel, "menu", NSHostingView(rootView: panel).fittingSize, dark: true)
        let editor = EditorView(model: model, canvas: CanvasView(model: model), copy: {}, flatten: {}, done: {})
        try await save(editor, "editor", CGSize(width: 1150, height: 655), dark: true)
        try await save(editor, "compact", CGSize(width: 700, height: 430), dark: true)
        try await save(ShotCard(shot: shot, store: store, hovering: true), "stack",
                       CGSize(width: Layout.cardW, height: Layout.cardH), dark: true)
        store.restoreSaved(shots: shots.prefix(3).map(\.url), recent: [])
        try await save(StackView(store: store), "badge", CGSize(width: Layout.miniW + 40, height: Layout.miniH + 40), dark: true)
        try await save(SendPopover(session: session), "send", sendSize, dark: true)
        let offline = SendPopover.Session(shots: [shot]) { throw BridgeError.notPaired(local: false) }
        let unpaired = SendPopover(session: offline)
        try await save(unpaired, "send-setup", NSHostingView(rootView: unpaired).fittingSize, dark: true)
        try await save(LibraryView(index: index, selection: [shot.url]), "library", LibraryWindowController.size)
        for section in SettingsSection.allCases {
            let settings = SettingsContent(model: SettingsModel(), section: .constant(section), setup: setup)
            try await save(settings, "settings-\(section.rawValue)", SettingsWindowController.size)
        }
    }
}
