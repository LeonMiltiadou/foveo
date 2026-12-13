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
            GeometryReader { geometry in
                sidebar(compact: geometry.size.height < 560)
            }.frame(width: 236)
            Hairline(vertical: true)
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

    private func sidebar(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                FoveoMark(size: 28)
                Text("Foveo").font(.system(size: 18, weight: .semibold))
            }.padding(.leading, 6).padding(.vertical, compact ? 2 : 8).padding(.bottom, compact ? 8 : 14)
            CaptureTiles(compact: true, capture: FoveoStudioWindow.capture)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    Hairline().padding(.vertical, compact ? 6 : 14)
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
            Hairline().padding(.bottom, compact ? 4 : 12)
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
            }.buttonStyle(QuietButton()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 15).padding(.vertical, compact ? 8 : 15).frame(maxHeight: .infinity).background(FoveoTheme.panel)
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary).padding(.leading, 10).padding(.top, 24).padding(.bottom, 6)
    }

    private func row(_ title: String, _ symbol: String, _ destination: StudioPage, count: Int? = nil) -> some View {
        let selected = destination == state.page
        return Button { state.navigate(destination) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 19).foregroundStyle(selected ? FoveoTheme.accent : FoveoTheme.secondary)
                Text(title).fontWeight(selected ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let count {
                    Text("\(count)").monospacedDigit().font(.callout).foregroundStyle(.secondary)
                } else if destination == .settings { Keycap("⌘,") }
            }
            .padding(.horizontal, 10).frame(height: 35)
        }.buttonStyle(QuietButton(selected: selected)).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func inlineEditor(_ canvas: CanvasView) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button(action: canvas.onDone) {
                    Label(state.page == .inbox ? "Back to AI Inbox" : "Back to Captures", systemImage: "arrow.left")
                }.keyboardShortcut("[").buttonStyle(.plain)
                Spacer()
                Text(canvas.model.shot.url.deletingPathExtension().lastPathComponent)
                    .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text("\(canvas.model.base.width) × \(canvas.model.base.height)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.horizontal, 18).frame(height: 50)
            Hairline()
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
                StatusLabel(title: activity.ready ? "Ready · \(activity.location)" : "Connect AI",
                            color: activity.ready ? FoveoTheme.ready : FoveoTheme.queued).truncationMode(.middle)
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
            }.padding(.horizontal, 12).frame(height: 34)
                .contentShape(Rectangle())
        }.buttonStyle(QuietButton()).help("AI & Chrome · \(activity.title)")
    }
}

struct StudioEmpty: View {
    let inbox: Bool
    let activity: InboxActivity
    let state: StudioState

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: inbox ? "tray" : "viewfinder")
                .font(.system(size: 36, weight: .light)).foregroundStyle(.secondary)
                .frame(width: 72, height: 64).studioCard()
            Text(inbox ? "Your inbox is empty" : "Take your first capture").font(FoveoTheme.title)
            Text(inbox ? "Send a capture to track when your notes are read and resolved." :
                    "Drag over an area, then click to pin a note.")
                .foregroundStyle(.secondary)
            Button { FoveoStudioWindow.capture(.pin) } label: {
                HStack { Text("Capture & Pin"); Keycap(HotKeys.Key.pin.label, inverted: true) }
            }.buttonStyle(StudioButton(primary: true)).padding(.top, 8)
            if !activity.ready { StudioConnection(activity: activity, state: state).frame(width: 150) }
        }.multilineTextAlignment(.center).padding(24)
    }
}
