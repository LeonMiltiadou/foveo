import SwiftUI

/// The Foveo window: Captures and Inbox in a calm two-item sidebar, with the editor inline.
struct StudioView: View {
    @ObservedObject var index: LibraryIndex
    @State private var state: StudioState
    @State private var activity: InboxActivity
    @State private var selection: Set<URL>

    init(index: LibraryIndex, selection: Set<URL> = [], state: StudioState? = nil,
         activity: InboxActivity? = nil, setup: BridgeSetup? = nil) {
        self.index = index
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
        let capturesSelected: Bool = if case .captures = state.page { true } else { false }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                FoveoMark(size: 26)
                Text("Foveo").font(.system(size: 17, weight: .semibold))
            }.padding(.leading, 6).padding(.vertical, compact ? 2 : 6).padding(.bottom, compact ? 8 : 12)
            SplitCaptureButton(capture: FoveoStudioWindow.capture)
            VStack(alignment: .leading, spacing: 2) {
                row("Captures", "photo.on.rectangle", .captures(.all),
                    selected: capturesSelected,
                    count: index.items.isEmpty ? nil : index.items.count)
                row("Inbox", "tray", .inbox,
                    selected: state.page == .inbox,
                    count: activity.openCount > 0 ? activity.openCount : nil,
                    prominent: true)
            }
            .padding(.top, compact ? 12 : 18)
            Spacer(minLength: 0)
            Hairline().padding(.bottom, compact ? 6 : 10)
            StudioConnection(activity: activity, showShortcut: true)
        }
        .padding(.horizontal, 14).padding(.vertical, compact ? 8 : 14).frame(maxHeight: .infinity).background(FoveoTheme.panel)
    }

    private func row(_ title: String, _ symbol: String, _ destination: StudioPage, selected: Bool,
                     count: Int? = nil, prominent: Bool = false) -> some View {
        Button { state.navigate(destination) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 19).foregroundStyle(selected ? FoveoTheme.ink : FoveoTheme.secondary)
                Text(title).fontWeight(selected ? .semibold : .regular).lineLimit(1)
                Spacer(minLength: 0)
                if let count { CountPill(count: count, prominent: prominent) }
            }
            .padding(.horizontal, 10).frame(height: 34)
        }.buttonStyle(QuietButton(selected: selected)).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func inlineEditor(_ canvas: CanvasView) -> some View {
        EditorView(model: canvas.model, canvas: canvas, copy: canvas.onCopy,
                   flatten: { state.finish(then: Actions.flatten) }, done: canvas.onDone,
                   activity: activity, inline: true,
                   backTitle: state.page == .inbox ? "Inbox" : "Captures",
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
                .background(Color.black.opacity(hoverPrimary ? 0.08 : 0))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Capture & Pin \(HotKeys.Key.pin.label)")
            .onHover { hoverPrimary = $0 }

            Color.white.opacity(0.28).frame(width: 1, height: 18)

            Menu {
                ForEach([HotKeys.Key.four, .eight, .nine], id: \.self) { key in
                    Button { capture(key) } label: {
                        Label("\(key.title)  \(key.label)", systemImage: key.symbol)
                    }
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 38)
                    .background(Color.black.opacity(hoverMenu ? 0.08 : 0))
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(.white)
            .fixedSize()
            .help("More capture modes")
            .accessibilityLabel("More capture modes")
            .onHover { hoverMenu = $0 }
        }
        .foregroundStyle(.white)
        .background(FoveoTheme.accent, in: shape)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.06), radius: 1, y: 1)
    }
}

/// The Hub line at the foot of the sidebar: calm when connected, an invitation when not.
struct StudioConnection: View {
    let activity: InboxActivity
    var showShortcut = false

    var body: some View {
        Button { SettingsWindowController.show(.connections) } label: {
            HStack(spacing: 9) {
                if activity.ready {
                    Circle().fill(FoveoTheme.accent).frame(width: 7, height: 7)
                } else {
                    Image(systemName: "link").font(.system(size: 11, weight: .semibold)).foregroundStyle(FoveoTheme.accent)
                }
                Text(activity.hubStatus)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(activity.ready ? FoveoTheme.secondary : FoveoTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if showShortcut {
                    Keycap("⌘,")
                } else {
                    Image(systemName: "arrow.right").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).frame(height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(QuietButton())
        .help("Settings → Connections · \(activity.title)")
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
            Text(inbox ? "Your Inbox is empty" : "Take your first capture").font(FoveoTheme.title)
            Text(inbox ? "Send a capture to see when your agent reads and resolves it." :
                    "Drag over an area, then click to pin a note.")
                .foregroundStyle(.secondary)
            Button { FoveoStudioWindow.capture(.pin) } label: {
                HStack { Text("Capture & Pin"); Keycap(HotKeys.Key.pin.label, inverted: true) }
            }.buttonStyle(StudioButton(primary: true)).padding(.top, 8)
            if !activity.ready { StudioConnection(activity: activity).frame(width: 190) }
        }.multilineTextAlignment(.center).padding(24)
    }
}
