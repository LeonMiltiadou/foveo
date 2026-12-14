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
        Group {
            if let editor = state.editor {
                inlineEditor(editor).id(ObjectIdentifier(editor))
            } else {
                HStack(spacing: 0) {
                    GeometryReader { geometry in
                        sidebar(compact: geometry.size.height < 560)
                    }.frame(width: 220)
                    Hairline(vertical: true)
                    Group {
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
                    }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .studioChrome()
        .modifier(ObserveInbox(activity: activity, showBatches: true))
        .onChange(of: state.page) { selection.removeAll() }
    }

    private func sidebar(compact: Bool) -> some View {
        let folders = Set(index.items.compactMap(\.folder)).sorted()
        let capturesSelected: Bool = if case .captures(let filter) = state.page { !filter.isFolder } else { false }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                FoveoMark(size: 26)
                Text("Foveo").font(.system(size: 17, weight: .semibold))
            }.padding(.leading, 6).padding(.vertical, compact ? 2 : 6).padding(.bottom, compact ? 8 : 12)
            SplitCaptureButton(capture: FoveoStudioWindow.capture)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    Hairline().padding(.vertical, compact ? 8 : 14)
                    row("Captures", "square.grid.2x2", .captures(.all),
                        selected: capturesSelected,
                        count: index.items.isEmpty ? nil : index.items.count)
                    row("AI Inbox", "tray", .inbox,
                        selected: state.page == .inbox,
                        count: activity.openCount > 0 ? activity.openCount : nil)
                    if !folders.isEmpty {
                        heading("Folders")
                        ForEach(folders, id: \.self) { folder in
                            let dest = StudioPage.captures(.folder(folder))
                            row(folder, "folder", dest, selected: state.page == dest)
                        }
                    }
                }
            }
            Hairline().padding(.bottom, compact ? 6 : 10)
            StudioConnection(activity: activity, state: state, showShortcut: true)
        }
        .padding(.horizontal, 14).padding(.vertical, compact ? 8 : 14).frame(maxHeight: .infinity).background(FoveoTheme.panel)
    }

    private func heading(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary).padding(.leading, 10).padding(.top, 22).padding(.bottom, 6)
    }

    private func row(_ title: String, _ symbol: String, _ destination: StudioPage, selected: Bool, count: Int? = nil) -> some View {
        Button { state.navigate(destination) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 19).foregroundStyle(selected ? FoveoTheme.accent : FoveoTheme.secondary)
                Text(title).fontWeight(selected ? .semibold : .regular).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if let count {
                    Text("\(count)").monospacedDigit().font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).frame(height: 36)
        }.buttonStyle(QuietButton(selected: selected)).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func inlineEditor(_ canvas: CanvasView) -> some View {
        EditorView(model: canvas.model, canvas: canvas, copy: canvas.onCopy,
                   flatten: { state.finish(then: Actions.flatten) }, done: canvas.onDone,
                   activity: activity, inline: true,
                   backTitle: state.page == .inbox ? "AI Inbox" : "Captures",
                   sent: { _ = state.completeSend() })
            .onAppear { DispatchQueue.main.async { canvas.window?.makeFirstResponder(canvas) } }
    }
}

typealias LibraryView = StudioView

private struct SplitCaptureButton: View {
    let capture: (HotKeys.Key) -> Void
    @State private var hoverPrimary = false
    @State private var hoverMenu = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9)
        HStack(spacing: 0) {
            Button { capture(.pin) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "viewfinder").font(.system(size: 14, weight: .medium))
                    Text("Capture").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    Keycap(HotKeys.Key.pin.label, inverted: true)
                }
                .padding(.leading, 12).padding(.trailing, 10)
                .frame(maxWidth: .infinity, minHeight: 38, maxHeight: 38)
                .background(FoveoTheme.onInk.opacity(hoverPrimary ? 0.08 : 0))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Capture & Pin \(HotKeys.Key.pin.label)")
            .onHover { hoverPrimary = $0 }

            FoveoTheme.onInk.opacity(0.18).frame(width: 1, height: 18)

            Menu {
                ForEach([HotKeys.Key.four, .eight, .nine], id: \.self) { key in
                    Button { capture(key) } label: {
                        Label("\(key.title)  \(key.label)", systemImage: key.symbol)
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(FoveoTheme.onInk)
                    .frame(width: 30, height: 38)
                    .background(FoveoTheme.onInk.opacity(hoverMenu ? 0.08 : 0))
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(FoveoTheme.onInk)
            .fixedSize()
            .help("More capture modes")
            .accessibilityLabel("More capture modes")
            .onHover { hoverMenu = $0 }
        }
        .foregroundStyle(FoveoTheme.onInk)
        .background(FoveoTheme.ink, in: shape)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.06), radius: 1, y: 1)
    }
}

struct StudioConnection: View {
    let activity: InboxActivity
    let state: StudioState
    var showShortcut = false

    var body: some View {
        let selected = showShortcut && state.page == .settings
        Button { state.navigate(.settings, section: .connections) } label: {
            HStack(spacing: 9) {
                Circle()
                    .fill(activity.ready ? FoveoTheme.ready : FoveoTheme.queued)
                    .frame(width: 7, height: 7)
                Text(activity.ready ? activity.location : "Connect AI")
                    .font(.callout.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? FoveoTheme.ink : FoveoTheme.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if showShortcut {
                    Keycap("⌘,")
                } else {
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).frame(height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(QuietButton(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help("Connections & Settings · \(activity.title)")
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
