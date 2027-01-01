import AppKit
import SwiftUI

/// The Foveo window: the branded rail (Library and Agent sections, Settings, the Hub), and beside it Captures,
/// the AI Inbox, Hands or Settings, with the editor inline. Foveo's only main window.
struct StudioView: View {
    @ObservedObject var index: LibraryIndex
    @State private var state: StudioState
    @State private var activity: InboxActivity
    @State private var selection: Set<URL>
    @State private var setup: BridgeSetup
    @StateObject private var settings = SettingsModel()
    @StateObject private var hands = HandsSettingsModel.make()
    /// Each notice restarts its own timer, even when the words repeat.
    private struct Notice: Equatable {
        let id = UUID()
        let text: String
    }
    @State private var notice: Notice?
    private let version: String?
    private let largeFiles: LargeFileNoticeStore

    init(index: LibraryIndex, selection: Set<URL> = [], state: StudioState? = nil,
         activity: InboxActivity? = nil, setup: BridgeSetup? = nil, version: String? = AppVersion.current(),
         largeFiles: LargeFileNoticeStore? = nil) {
        self.index = index
        self.version = version
        self.largeFiles = largeFiles ?? .shared
        _selection = State(initialValue: selection)
        _state = State(initialValue: state ?? StudioState())
        _activity = State(initialValue: activity ?? InboxActivity())
        _setup = State(initialValue: setup ?? BridgeSetup())
    }

    var body: some View {
        Group {
            if let editor = state.editor {
                inlineEditor(editor).id(ObjectIdentifier(editor))
            } else if let video = state.video {
                VideoEditorView(model: video, backTitle: state.page.title,
                                done: { state.finish() }, sent: { _ = state.completeSend() })
                    .id(ObjectIdentifier(video))
            } else {
                HStack(spacing: 0) {
                    StudioRail(index: index, state: state, activity: activity, handsOn: hands.snapshot.enabled,
                               version: version) { notice = Notice(text: $0) }
                    Hairline(vertical: true)
                    VStack(spacing: 0) {
                        if largeFiles.isVisible {
                            LargeFileBanner(store: largeFiles)
                            Hairline()
                        }
                        Group {
                            switch state.page {
                            case .inbox:
                                StudioInbox(activity: activity, items: index.items, state: state)
                            case .captures(let filter):
                                CapturesPane(index: index, selection: $selection, filter: filter,
                                             query: $state.query, activity: activity, state: state)
                            case .hands:
                                StudioHandsPane(model: hands)
                            case .settings(let section):
                                StudioSettingsPane(model: settings, setup: setup, section: section) {
                                    state.navigate(.settings($0))
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(MacChrome.window)
                }
            }
        }
        .studioChrome(MacChrome.window)
        .environment(activity)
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
        // The rail's Hands pill follows hands.json, however it was changed.
        .onAppear { hands.peek() }
        .onReceive(NotificationCenter.default.publisher(for: .foveoSettingsChanged)) { _ in hands.peek() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in hands.peek() }
    }

    private func inlineEditor(_ canvas: CanvasView) -> some View {
        EditorView(model: canvas.model, canvas: canvas, copy: canvas.onCopy, done: canvas.onDone,
                   activity: activity, inline: true,
                   backTitle: state.page.title,
                   sent: { _ = state.completeSend() })
            .onAppear { DispatchQueue.main.async { canvas.window?.makeFirstResponder(canvas) } }
    }
}

typealias LibraryView = StudioView

/// The Hands and Settings panes' measurements.
enum StudioPaneLayout {
    /// The cards' left edge, and the header's.
    static let inset: CGFloat = 28
    /// Settings cards read best at this width; a wider window leaves calm space on the right.
    static let readableWidth: CGFloat = 720
    /// The pane beside the rail, at the window's default size.
    @MainActor static var paneSize: CGSize {
        CGSize(width: FoveoStudioWindow.size.width - StudioRail.width, height: FoveoStudioWindow.size.height)
    }
}

/// The top of the Hands and Settings panes: a calm title and one line under it, with room for one action on
/// the right. Lines up with the cards below it.
struct StudioPaneHeader<Trailing: View>: View {

    let title: String
    let subtitle: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 19, weight: .bold)).tracking(-0.3)
                Text(subtitle).font(.system(size: 11.5)).foregroundStyle(MacChrome.faint)
            }
            .lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, StudioPaneLayout.inset).padding(.top, 14).padding(.bottom, 8)
        .frame(minHeight: 58)
        // The action lines up with the cards' right edge, not the window's.
        .frame(maxWidth: StudioPaneLayout.readableWidth + 2 * StudioPaneLayout.inset, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WindowDragArea())
        .background(LinearGradient(colors: [MacChrome.headerWash, MacChrome.headerWash.opacity(0)],
                                   startPoint: .top, endPoint: .bottom))
    }
}

extension View {
    /// A Settings or Hands page's column: lined up with the pane header and kept to a readable width.
    func studioReadable() -> some View {
        padding(.horizontal, StudioPaneLayout.inset).padding(.top, 20).padding(.bottom, 28)
            .frame(maxWidth: StudioPaneLayout.readableWidth + 2 * StudioPaneLayout.inset,
                   alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Studio → Hands: the header with Copy Test Prompt once an agent can try it, then the Hands groups.
struct StudioHandsPane: View {
    @ObservedObject var model: HandsSettingsModel

    var body: some View {
        VStack(spacing: 0) {
            StudioPaneHeader(title: "Hands", subtitle: "Let AI agents on this Mac drive apps and tabs while you watch") {
                if model.snapshot.canCopyTestPrompt {
                    if model.promptCopied {
                        Label("Copied", systemImage: "checkmark").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(FoveoTheme.ready).frame(height: 26)
                    } else {
                        Button { model.copyTestPrompt() } label: {
                            Label("Copy Test Prompt", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(StudioButton(small: true))
                        .help("Copies \u{201C}\(HandsSettingsModel.testPrompt)\u{201D} to paste into a new chat")
                    }
                }
            }
            Hairline()
            HandsSettingsView(model: model)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The Hub line at the foot of the sidebar: "● Hub active · 2 agents" and ⌘, on one line, never
/// truncated. An invitation when nothing is connected.
struct StudioConnection: View {
    let activity: InboxActivity
    var showShortcut = false

    var body: some View {
        Button { FoveoStudioWindow.showSettings(.connections) } label: {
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
