import SwiftUI

struct StudioView: View {
    @ObservedObject var index: LibraryIndex
    @State private var state: StudioState
    @State private var activity: InboxActivity
    @StateObject private var settings = SettingsModel()
    private let setup: BridgeSetup?
    @State private var selection: Set<URL>

    init(index: LibraryIndex, selection: Set<URL> = [], state: StudioState? = nil,
         activity: InboxActivity? = nil, setup: BridgeSetup? = nil) {
        self.index = index
        self.setup = setup
        _selection = State(initialValue: selection)
        _state = State(initialValue: state ?? StudioState())
        _activity = State(initialValue: activity ?? InboxActivity())
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            Group {
                if let editor = state.editor {
                    inlineEditor(editor).id(ObjectIdentifier(editor))
                } else {
                    switch state.page {
                    case .inbox:
                        StudioInbox(activity: activity, items: index.items, state: state)
                    case .captures(let filter):
                        CapturesPane(index: index, selection: $selection, filter: filter,
                                     query: $state.query, activity: activity, state: state)
                    case .settings:
                        SettingsContent(model: settings, section: Binding(get: { state.section }, set: state.selectSection),
                                        setup: setup ?? BridgeSetup())
                    }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .studioChrome()
        .modifier(ObserveInbox(activity: activity, showBatches: true))
        .onChange(of: state.page) { selection.removeAll() }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                FoveoMark(size: 34)
                Text("Foveo").font(.system(size: 21, weight: .bold))
            }.padding(.bottom, 21)
            CaptureTiles(compact: true, capture: FoveoStudioWindow.capture)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    heading("Workspace")
                    row("AI Inbox", "tray", .inbox, count: activity.openCount)
                    ForEach(LibraryFilter.sections, id: \.self) { filter in
                        row(filter.title, filter.symbol, .captures(filter), count: filter == .all ? index.items.count : nil)
                    }
                    let folders = Set(index.items.compactMap(\.folder)).sorted()
                    if !folders.isEmpty {
                        heading("Folders")
                        ForEach(folders, id: \.self) { row($0, "folder", .captures(.folder($0))) }
                    }
                }
            }
            Divider().padding(.bottom, 12)
            StudioConnection(activity: activity, state: state).padding(.bottom, 7)
            row("Settings", "gearshape", .settings)
            Button {
                guard Outside.allows("finder") else { return }
                NSWorkspace.shared.open(Library.root)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "folder").frame(width: 19)
                    Text("Show in Finder")
                    Spacer()
                    Image(systemName: "arrow.up.right").font(.caption)
                }.padding(.horizontal, 10).frame(height: 34).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(15).frame(width: 236).background(FoveoTheme.panel)
    }

    private func heading(_ title: String) -> some View {
        Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(1.1)
            .foregroundStyle(.secondary).padding(.leading, 10).padding(.top, 24).padding(.bottom, 6)
    }

    private func row(_ title: String, _ symbol: String, _ destination: StudioPage, count: Int? = nil) -> some View {
        let selected = destination == state.page
        return Button { state.navigate(destination) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 19)
                Text(title).fontWeight(selected ? .semibold : .medium).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let count {
                    let active = destination == .inbox && count > 0
                    Text("\(count)").monospacedDigit().font(.caption.bold())
                        .padding(.horizontal, 7).frame(height: 19)
                        .foregroundStyle(active ? FoveoTheme.canvas : Color.primary.opacity(0.75))
                        .background(active ? FoveoTheme.cyan : Color.primary.opacity(0.08), in: Capsule())
                } else if destination == .settings { Keycap("⌘,") }
            }
            .padding(.horizontal, 10).frame(height: 35)
            .foregroundStyle(selected ? FoveoTheme.cyan : Color.primary.opacity(0.88))
            .background(selected ? FoveoTheme.cyan.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func inlineEditor(_ canvas: CanvasView) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: canvas.onDone) {
                    Label(state.page == .inbox ? "Back to AI Inbox" : "Back to Captures", systemImage: "arrow.left")
                }.keyboardShortcut("[").buttonStyle(.plain).foregroundStyle(FoveoTheme.cyan)
                Spacer()
                Text(canvas.model.shot.url.deletingPathExtension().lastPathComponent)
                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text("·  \(canvas.model.base.width) × \(canvas.model.base.height)").foregroundStyle(.secondary)
            }.padding(.horizontal, 18).frame(height: 50)
            Divider()
            EditorView(model: canvas.model, canvas: canvas, copy: canvas.onCopy,
                       flatten: { state.finish(then: Actions.flatten) }, done: canvas.onDone,
                       activity: activity, inline: true)
        }
        .onAppear { DispatchQueue.main.async { canvas.window?.makeFirstResponder(canvas) } }
    }
}

typealias LibraryView = StudioView

struct StudioConnection: View {
    let activity: InboxActivity
    let state: StudioState

    var body: some View {
        Button { state.navigate(.settings, section: .bridge) } label: {
            HStack(spacing: 9) {
                Circle().fill(activity.ready ? Color.green : .orange).frame(width: 8, height: 8)
                Text(activity.ready ? "Ready · \(activity.location)" : "Connect AI")
                    .font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 12).frame(height: 38).studioCard(radius: 9, fill: FoveoTheme.card)
                .contentShape(Rectangle())
        }.buttonStyle(.plain).help("AI & Chrome · \(activity.title)")
    }
}

struct StudioEmpty: View {
    let inbox: Bool
    let activity: InboxActivity
    let state: StudioState

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: inbox ? "tray" : "viewfinder")
                .font(.system(size: 40, weight: .light)).foregroundStyle(FoveoTheme.cyan)
                .frame(width: 86, height: 86).background(FoveoTheme.cyan.opacity(0.1), in: Circle())
            Text(inbox ? "Send your first capture to AI" : "Capture your first screen for AI").font(.title.bold())
            Text(inbox ? "Track when your AI reads a capture and resolves your notes." :
                    "Choose an area, pin a note, then send it to your AI.")
                .foregroundStyle(.secondary)
            Button { FoveoStudioWindow.capture(.pin) } label: {
                HStack { Label("Capture & Pin", systemImage: "viewfinder"); Text("⇧⌘A").opacity(0.75) }
            }.buttonStyle(StudioButton(primary: true)).padding(.top, 10)
            StudioConnection(activity: activity, state: state).frame(width: 200)
        }.multilineTextAlignment(.center).padding(24)
    }
}
