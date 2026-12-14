import SwiftUI

/// The Foveo window: the branded rail (Library and Agent sections, the Hub), Captures or the AI Inbox beside
/// it, and the editor inline.
struct StudioView: View {
    @ObservedObject var index: LibraryIndex
    @State private var state: StudioState
    @State private var activity: InboxActivity
    @State private var selection: Set<URL>
    /// Each notice restarts its own timer, even when the words repeat.
    private struct Notice: Equatable {
        let id = UUID()
        let text: String
    }
    @State private var notice: Notice?
    private let version: String?

    init(index: LibraryIndex, selection: Set<URL> = [], state: StudioState? = nil,
         activity: InboxActivity? = nil, setup: BridgeSetup? = nil, version: String? = AppVersion.current()) {
        self.index = index
        self.version = version
        _selection = State(initialValue: selection)
        _state = State(initialValue: state ?? StudioState())
        _activity = State(initialValue: activity ?? InboxActivity())
    }

    var body: some View {
        Group {
            if let editor = state.editor {
                inlineEditor(editor).id(ObjectIdentifier(editor))
            } else if let video = state.video {
                VideoEditorView(model: video, backTitle: state.page == .inbox ? "Inbox" : "Captures",
                                done: { state.finish() }, sent: { _ = state.completeSend() })
                    .id(ObjectIdentifier(video))
            } else {
                HStack(spacing: 0) {
                    StudioRail(index: index, state: state, activity: activity, version: version) { notice = Notice(text: $0) }
                    Hairline(vertical: true)
                    Group {
                        switch state.page {
                        case .inbox:
                            StudioInbox(activity: activity, items: index.items, state: state)
                        case .captures(let filter):
                            CapturesPane(index: index, selection: $selection, filter: filter,
                                         query: $state.query, activity: activity, state: state)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(MacChrome.window)
                }
            }
        }
        .studioChrome(MacChrome.window)
        .overlay(alignment: .bottom) {
            if let notice {
                Text(notice.text).font(.system(size: 12.5, weight: .medium)).multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 9).frame(maxWidth: 420)
                    .background(MacChrome.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(MacChrome.line2, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
                    .padding(.bottom, 20).allowsHitTesting(false)
            }
        }
        .task(id: notice) {
            guard notice != nil else { return }
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { notice = nil }
        }
        .modifier(ObserveInbox(activity: activity, showBatches: true))
        .onChange(of: state.page) { selection.removeAll() }
    }

    private func inlineEditor(_ canvas: CanvasView) -> some View {
        EditorView(model: canvas.model, canvas: canvas, copy: canvas.onCopy, done: canvas.onDone,
                   activity: activity, inline: true,
                   backTitle: state.page == .inbox ? "Inbox" : "Captures",
                   sent: { _ = state.completeSend() })
            .onAppear { DispatchQueue.main.async { canvas.window?.makeFirstResponder(canvas) } }
    }
}

typealias LibraryView = StudioView

/// The Hub line at the foot of the sidebar: "● Hub active · 2 agents" and ⌘, on one line, never
/// truncated. An invitation when nothing is connected.
struct StudioConnection: View {
    let activity: InboxActivity
    var showShortcut = false

    var body: some View {
        Button { SettingsWindowController.show(.connections) } label: {
            HStack(spacing: 8) {
                if activity.ready {
                    LiveDot()
                } else {
                    Image(systemName: "powerplug").font(.system(size: 10.5))
                        .foregroundStyle(FoveoTheme.secondary)
                        .frame(width: 18, height: 18).background(MacChrome.fill2, in: RoundedRectangle(cornerRadius: 5))
                }
                ViewThatFits(in: .horizontal) {
                    label(activity.ready ? "Hub active · \(activity.shortTarget)" : "No agent yet")
                    label(activity.ready ? "Hub active" : "Connect")
                }
                Spacer(minLength: 2)
                if showShortcut { Text("⌘,").font(MacChrome.mono).foregroundStyle(MacChrome.faint).fixedSize() }
            }
            .padding(.horizontal, 8).frame(height: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(QuietButton())
        .help("Settings → Connections · \(activity.title)")
        .accessibilityLabel(activity.ready ? "Hub active, \(activity.shortTarget)" : "Connect an agent")
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary).lineLimit(1).fixedSize()
    }
}

struct StudioEmpty: View {
    let inbox: Bool
    let activity: InboxActivity
    let state: StudioState

    var body: some View {
        VStack(spacing: 0) {
            ZeroArt(resolved: false).padding(.bottom, 22)
            Text(inbox ? "Your Inbox is empty" : "Take your first capture")
                .font(.system(size: 17, weight: .semibold))
            Text(inbox ? "Send a capture to see when your agent reads and resolves it." :
                    "Drag over an area, then click to pin a note.")
                .font(.system(size: 13)).foregroundStyle(FoveoTheme.secondary).frame(maxWidth: 300)
                .padding(.top, 6).padding(.bottom, 18)
            Button { FoveoStudioWindow.capture(.pin) } label: {
                HStack(spacing: 7) {
                    Image(systemName: "mappin.and.ellipse")
                    Text("Capture & Pin")
                    Keycap(HotKeys.Key.pin.label)
                }
            }.buttonStyle(StudioButton())
            if !activity.ready { StudioConnection(activity: activity).frame(width: 190).padding(.top, 10) }
        }.multilineTextAlignment(.center).padding(30)
    }
}

/// Three stacked cards with a pin dropping onto the top one: the quiet picture for empty states.
struct ZeroArt: View {
    var resolved = false

    var body: some View {
        ZStack {
            card.rotationEffect(.degrees(-7)).scaleEffect(0.88).offset(y: -12).opacity(0.5)
            card.rotationEffect(.degrees(5)).scaleEffect(0.94).offset(y: -6).opacity(0.75)
            card.overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 8) {
                    Capsule().fill(MacChrome.fill2).frame(width: 58, height: 6)
                    Capsule().fill(MacChrome.fill2).frame(width: 58, height: 6)
                    Capsule().fill(MacChrome.fill).frame(width: 58, height: 6)
                }.padding(.leading, 12).padding(.top, 16)
            }
            .offset(y: 4)
            PinBadge(number: 1, resolved: resolved).offset(x: 40, y: -6)
        }
        .frame(width: 150, height: 110)
        .accessibilityHidden(true)
    }

    private var card: some View {
        RoundedRectangle(cornerRadius: 10).fill(MacChrome.window)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MacChrome.line2, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.18), radius: 10, y: 6)
            .frame(width: 110, height: 70)
    }
}
