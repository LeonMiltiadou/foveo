import AppKit
import AVFoundation
import QuickLookThumbnailing
import SwiftUI

enum LibraryFilter: Hashable {
    case all, screenshots, videos, pinned, starred, folder(String)

    /// The filter pills over the grid. Starred lives in the sidebar.
    static let pills: [Self] = [.all, .screenshots, .videos, .pinned]

    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }

    var pillTitle: String {
        switch self {
        case .all: "All"
        case .screenshots: "Screenshots"
        case .videos: "Videos"
        case .pinned: "Pinned"
        case .starred: "Starred"
        case .folder(let path): path
        }
    }

    var title: String {
        switch self {
        case .all: "Captures"
        case .screenshots: "Screenshots"
        case .videos: "Videos"
        case .pinned: "Pinned"
        case .starred: "Starred"
        case .folder(let path): path
        }
    }

    var symbol: String {
        switch self {
        case .all: "square.grid.2x2"
        case .screenshots: "photo"
        case .videos: "play.rectangle"
        case .pinned: "mappin.and.ellipse"
        case .starred: "star"
        case .folder: "folder"
        }
    }

    func matches(_ item: LibraryIndex.Item, query: String) -> Bool {
        let included: Bool = switch self {
        case .all: true
        case .screenshots: item.kind == .still
        case .videos: item.kind == .video
        case .pinned: item.pinCount > 0
        case .starred: item.kept
        case .folder(let path): item.folder == path || item.folder?.hasPrefix(path + "/") == true
        }
        return included && (query.isEmpty || [item.name, item.source, item.folder].contains {
            $0?.localizedStandardContains(query) == true
        })
    }

    func count(in items: [LibraryIndex.Item]) -> Int { items.filter { matches($0, query: "") }.count }
}

/// The live line under the Captures title: "12 captures · 2 recordings", plus how many are with your agents.
enum CaptureStats {
    static func line(_ items: [LibraryIndex.Item], open: Int) -> String {
        let videos = items.filter { $0.kind == .video }.count
        var parts = ["\(items.count) capture\(items.count == 1 ? "" : "s")", "\(videos) recording\(videos == 1 ? "" : "s")"]
        if open > 0 { parts.append("\(open) with your agents") }
        return parts.joined(separator: " · ")
    }

    /// The batch each capture went out in, newest batch first, for its status on the card.
    @MainActor static func batches(for items: [LibraryIndex.Item], activity: InboxActivity) -> [URL: BatchSummary] {
        var found: [URL: BatchSummary] = [:]
        for batch in activity.recent {
            let key = Usage.receiptKey(batch.id, destination: activity.destination)
            for item in items where found[item.url] == nil && item.receiptsByInbox[key.inbox]?.contains(key.batch) == true {
                found[item.url] = batch
            }
        }
        return found
    }
}

struct CapturesPane: View {
    @ObservedObject var index: LibraryIndex
    @Binding var selection: Set<URL>
    let filter: LibraryFilter
    @Binding var query: String
    let activity: InboxActivity
    let state: StudioState
    @State private var sending = false
    @State private var notice: String?
    @State private var noticeID = 0

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let items = index.items.filter { filter.matches($0, query: search) }
        let chosen = items.filter { selection.contains($0.url) }
        VStack(spacing: 0) {
            header
            Hairline()
            if items.isEmpty {
                if index.isScanning {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filter == .all && search.isEmpty {
                    StudioEmpty(inbox: false, activity: activity, state: state)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    EmptyLibrary(filter: filter, searching: !search.isEmpty)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                LibraryGrid(items: items, selection: $selection, featured: filter == .all && search.isEmpty,
                            batches: CaptureStats.batches(for: items, activity: activity), notify: show)
            }
            if !chosen.isEmpty {
                Hairline()
                ViewThatFits(in: .horizontal) {
                    actions(chosen, compact: false)
                    actions(chosen, compact: true)
                }
                .padding(.horizontal, 16).padding(.vertical, 10).background(MacChrome.sidebar)
            }
        }
        .frame(minWidth: 450, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(CanvasBackdrop())
        .overlay(alignment: .bottom) {
            if let notice {
                Text(notice).font(.system(size: 12.5, weight: .medium)).padding(.horizontal, 14).padding(.vertical, 9)
                    .background(MacChrome.raised, in: Capsule())
                    .overlay(Capsule().strokeBorder(MacChrome.line2, lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
                    .padding(.bottom, 62).allowsHitTesting(false)
            }
        }
        .onChange(of: filter) { selection = [] }
        .onChange(of: query) { selection = [] }
        .onChange(of: index.items) { selection.formIntersection(items.map(\.url)) }
    }

    /// The title with live stats, search, and the filter pills.
    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(filter.title).font(.system(size: 19, weight: .bold)).tracking(-0.3)
                    Text(CaptureStats.line(index.items, open: activity.openCount))
                        .font(.system(size: 11.5)).foregroundStyle(MacChrome.faint).monospacedDigit()
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                ChromeSearchField(prompt: "Search captures", text: $query, width: 220,
                                  focusRequest: state.searchFocusRequest, keycap: "⌘F")
            }
            if !index.items.isEmpty {
                HStack(spacing: 6) {
                    ForEach(LibraryFilter.pills, id: \.self) { pill($0) }
                    if filter.isFolder || filter == .starred { pill(filter) }
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 16).padding(.top, 13).padding(.bottom, 10)
        .background(WindowDragArea())
        .background(LinearGradient(colors: [MacChrome.headerWash, MacChrome.headerWash.opacity(0)],
                                   startPoint: .top, endPoint: .bottom))
    }

    private func pill(_ pill: LibraryFilter) -> some View {
        FilterPill(title: pill.pillTitle, count: pill.count(in: index.items), on: filter == pill) {
            state.navigate(.captures(pill == filter && pill != .all ? .all : pill))
        }
    }

    private func actions(_ chosen: [LibraryIndex.Item], compact: Bool) -> some View {
        let starred = chosen.allSatisfy(\.kept)
        return HStack(spacing: 8) {
            Button {
                LibraryActions.star(chosen, keep: !starred, index: index)
            } label: { Image(systemName: starred ? "star.fill" : "star") }
                .help(starred ? "Remove star" : "Star and keep").accessibilityLabel(starred ? "Unstar" : "Star")
            if !compact { Text("\(chosen.count) selected").foregroundStyle(.secondary).monospacedDigit() }
            Spacer(minLength: 4)
            Button {
                LibraryActions.addToStack(chosen)
                show("Added to stack")
            } label: { Label("Add to Stack", systemImage: "square.stack") }
                .help("Put back on the floating stack")
            let files = chosen.contains { $0.kind != .still }
            Button { show(LibraryActions.copy(chosen) ? "Copied" : "Couldn’t prepare images") } label: {
                Label(files ? "Copy File" : "Copy", systemImage: "doc.on.doc")
            }.help(files ? "Copy the file to paste into a chat or Finder" : "Copy")
            if chosen.count == 1, let first = chosen.first {
                Button { LibraryActions.open(first) } label: {
                    Label(LibraryActions.openTitle(first.kind), systemImage: LibraryActions.openSymbol(first.kind))
                }.help(LibraryActions.openHelp(first.kind))
            }
            if files {
                Button { LibraryActions.reveal(chosen) } label: {
                    Label("Reveal", systemImage: "folder")
                }.help("Show in Finder")
            }
            if LibraryActions.canSend(chosen) {
                SendToAI(shots: chosen.reversed().map { Shot(url: $0.url, created: $0.created, loadPreview: false) },
                         placement: .library, showing: $sending)
            } else {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                    .help("GIFs can’t be sent yet. Copy the file, or capture a still to send it to your agent.")
            }
        }
        .buttonStyle(StudioButton(small: true))
        .labelStyle(LibraryActionLabel(compact: compact))
    }

    private func show(_ message: String) {
        noticeID += 1
        let id = noticeID
        notice = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { if noticeID == id { notice = nil } }
    }
}

private struct LibraryActionLabel: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
            if !compact { configuration.title }
        }
    }
}

private struct EmptyLibrary: View {
    let filter: LibraryFilter
    let searching: Bool

    var body: some View {
        ContentUnavailableView {
            Label(searching ? "No matching captures" : filter == .all ? "Your captures will appear here" : "No captures here yet",
                  systemImage: searching ? "magnifyingglass" : filter.symbol)
        } description: {
            Text(searching ? "Try a file name, app or folder." : hint)
        }
    }

    private var hint: String {
        switch filter {
        case .all: "Press ⇧⌘4 to capture an area."
        case .screenshots: "Press ⇧⌘4 to capture an area."
        case .videos: "Record your screen to send an agent its keyframes."
        case .pinned: "Open a capture and click to drop a pin."
        case .starred: "Select a capture and click the star to keep it."
        case .folder: "Choose Captures to see your whole library."
        }
    }
}

extension LibraryIndex.Item {
    /// "Screenshot 15.49.57" for macOS-style names (the date is on the line below); other names as they are.
    var shortName: String {
        guard let range = name.range(of: #"\d{4}-\d{2}-\d{2} at "#, options: .regularExpression) else { return name }
        return name.replacingCharacters(in: range, with: "")
    }

    /// What a card calls it: the window it was taken in, else the app, else the short file name.
    var title: String {
        if let source {
            let parts = source.components(separatedBy: " · ")
            if let window = parts.dropFirst().joined(separator: " · ").nilIfBlank { return window }
            if let app = parts.first?.nilIfBlank { return app }
        }
        return shortName
    }

    /// The app it was taken in, from what Foveo saw at capture time ("Safari"). Recordings without one
    /// are of the screen itself.
    var app: String? { sourceApp ?? (kind == .video ? "Screen" : nil) }

    /// Clean-up will clear it within the next couple of days.
    func isLeavingSoon(now: Date = Date()) -> Bool {
        guard let plan = cleanup else { return false }
        return plan.date <= now.addingTimeInterval(Double(Cleanup.soonDays) * 86_400)
    }
}

extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// One capture card, raised off the canvas: the shot with its app, pins and redactions on it, a title and
/// "3 pins · 2 min ago" under it. Recordings carry a play pill and their keyframes along the bottom edge.
/// Hover lifts the card and brings up Open & Pin, Send to AI and Copy over the shot.
struct LibraryTile: View {
    static let padding: CGFloat = 6
    /// Room under the shot for the title and one line of detail.
    static let metaHeight: CGFloat = 44
    /// The quick-action bar over the bottom of the shot.
    static let quickBarHeight: CGFloat = 35

    static func height(width: CGFloat) -> CGFloat { (width - padding * 2) * 10 / 16 + padding * 2 + metaHeight }

    /// Whether a click (top-left origin) lands on the card's own buttons rather than opening it.
    static func isControl(at point: CGPoint, in size: CGSize) -> Bool {
        let shotBottom = size.height - padding - metaHeight
        if point.y > shotBottom - quickBarHeight - padding && point.y <= shotBottom { return true }
        return point.y > shotBottom && point.x > size.width - 36
    }

    let item: LibraryIndex.Item
    let selected: Bool
    /// The newest recording or pinned capture at the top of Today, shown large.
    var featured = false
    /// The batch it went out in, for its status.
    var batch: BatchSummary? = nil
    @State private var hovered = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var sending = false
    @State private var copied = false

    var body: some View {
        let showActions = hovered || sending || voiceOver
        VStack(alignment: .leading, spacing: 0) {
            shot(showActions: showActions)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.black.opacity(0.22), lineWidth: 0.5))
            meta.frame(height: Self.metaHeight)
        }
        .padding(Self.padding)
        .raisedCard(radius: 12, lifted: hovered)
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(FoveoTheme.accent, lineWidth: selected ? 2 : 0))
        .offset(y: hovered ? -2 : 0)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: hovered)
        .padding(.top, 2)
        .contentShape(Rectangle())
        .onHover { hovered = $0; if !$0 { copied = false } }
        .help(item.name)
        .onChange(of: item.url) { sending = false; hovered = false }
    }

    private func shot(showActions: Bool) -> some View {
        ZStack {
            Color.white
            CaptureThumbnail(item: item, mode: .fill, large: featured)
        }
        .overlay(alignment: .topLeading) {
            if let app = item.app { SourceBadge(app: app).padding(6) }
        }
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 4) {
                if item.redactionCount > 0 { RedactionBadge() }
                if item.pinCount > 0 { PinCountBadge(count: item.pinCount) }
            }
            .padding(6)
        }
        .overlay(alignment: .bottomLeading) {
            if item.kind == .video {
                VideoPill(item: item, frames: featured).padding(.leading, 8).padding(.bottom, 9)
                    .opacity(showActions ? 0 : 1)
            } else if item.kind == .gif {
                Text("GIF").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                    .padding(.horizontal, 7).frame(height: 18).background(.black.opacity(0.6), in: Capsule()).padding(8)
                    .opacity(showActions ? 0 : 1)
            }
        }
        .overlay(alignment: .bottom) {
            if item.kind == .video { KeyframeTrack(item: item) }
        }
        .overlay(alignment: .bottom) {
            if showActions { quickBar.padding(Self.padding).transition(.opacity.combined(with: .offset(y: 6))) }
        }
        .animation(.easeOut(duration: 0.16), value: showActions)
    }

    /// Open & Pin, Send to AI, Copy: labels when there's room, icons when there isn't.
    private var quickBar: some View {
        HStack(spacing: 4) {
            Button { LibraryActions.open(item) } label: {
                HStack(spacing: 4) {
                    Image(systemName: "mappin.and.ellipse")
                    Text(item.kind == .gif ? "Open" : "Open & Pin")
                }
            }
            .buttonStyle(QuickBarButton(primary: true))
            .help(LibraryActions.openHelp(item.kind))
            if LibraryActions.canSend([item]) {
                SendToAI(shots: [Shot(url: item.url, created: item.created, loadPreview: false)],
                         placement: .quick, showing: $sending)
                    .frame(maxWidth: featured ? .infinity : 27)
            }
            Button { copied = LibraryActions.copy([item]) } label: {
                HStack(spacing: 4) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    if featured { Text(copied ? "Copied" : "Copy") }
                }
            }
            .buttonStyle(QuickBarButton())
            .frame(maxWidth: featured ? .infinity : 27)
            .help(item.kind == .still ? "Copy" : "Copy the file").accessibilityLabel("Copy")
        }
        .padding(4)
        .background(MacChrome.overlayGlass, in: RoundedRectangle(cornerRadius: 9))
        .background(RoundedRectangle(cornerRadius: 9).fill(.ultraThinMaterial).shadow(color: .black.opacity(0.3), radius: 8, y: 4))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(MacChrome.line2, lineWidth: 0.5))
        .environment(\.quickBarLabels, featured)
    }

    private var meta: some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: featured ? 4 : 2) {
                Text(item.title).font(.system(size: featured ? 13.5 : 12, weight: .semibold))
                    .lineLimit(1).truncationMode(.tail)
                HStack(spacing: 5) {
                    if let plan = item.cleanup, item.isLeavingSoon() {
                        Label("Goes \(Cleanup.when(plan.date)) · \(plan.reason == .used ? "used" : "never used")",
                              systemImage: "hourglass")
                            .help("Cleanup clears this loose inbox shot soon")
                    } else {
                        if featured, let batch { StatusPill(status: batch.status, agent: StudioInbox.agent(for: batch)) }
                        if item.sent && !(featured && batch != nil) {
                            Image(systemName: "paperplane").help("Sent to your agent")
                        }
                        Text(caption)
                        if let folder = item.folder { Text("· \(folder)") }
                    }
                }
                .font(.system(size: 10.5)).foregroundStyle(MacChrome.faint).lineLimit(1)
                .help(item.created.formatted(date: .abbreviated, time: .shortened))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                LibraryActions.star([item], keep: !item.kept, index: .shared)
            } label: {
                Image(systemName: item.kept ? "star.fill" : "star").font(.system(size: 12))
                    .foregroundStyle(item.kept ? MacChrome.star : FoveoTheme.secondary)
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(QuietButton())
            .opacity(item.kept || hovered || voiceOver ? 1 : 0)
            .help(item.kept ? "Unstar" : "Star").accessibilityLabel(item.kept ? "Unstar" : "Star")
        }
        .padding(.leading, 4).padding(.trailing, 1).padding(.top, 2)
    }

    private var caption: String {
        let time = RelativeStamp.text(for: item.created)
        if item.kind == .video {
            return item.pinCount > 0 ? "Screen recording · \(item.pinCount) pin\(item.pinCount == 1 ? "" : "s") · \(time)"
                : "Screen recording · \(time)"
        }
        return RelativeStamp.caption(pins: item.pinCount, date: item.created)
    }
}

private struct QuickBarLabelsKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// Whether the card's quick-action bar has room to label every button.
    var quickBarLabels: Bool {
        get { self[QuickBarLabelsKey.self] }
        set { self[QuickBarLabelsKey.self] = newValue }
    }
}

/// A button in a card's quick-action bar: coral for the primary action, a quiet fill for the rest.
struct QuickBarButton: ButtonStyle {
    var primary = false
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold)).lineLimit(1)
            .foregroundStyle(primary ? .white : FoveoTheme.ink)
            .padding(.horizontal, 6).frame(maxWidth: .infinity).frame(height: 25)
            .background(primary ? (hover ? FoveoTheme.accentHover : FoveoTheme.accent) : (hover ? MacChrome.fill3 : MacChrome.fill2),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay(alignment: .top) { if primary { Color.white.opacity(0.25).frame(height: 1).padding(.horizontal, 4) } }
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .onHover { hover = $0 }
    }
}

/// The app a capture was taken in, on a dark frosted capsule over the shot.
struct SourceBadge: View {
    let app: String
    var compact = false

    static func symbol(for app: String) -> String {
        switch app.lowercased() {
        case "safari": "safari"
        case "screen": "display"
        case let name where name.contains("chrome") || name.contains("arc") || name.contains("firefox")
            || name.contains("edge") || name.contains("brave"): "globe"
        case let name where name.contains("xcode") || name.contains("code") || name.contains("terminal"): "chevron.left.forwardslash.chevron.right"
        default: "macwindow"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: Self.symbol(for: app)).font(.system(size: 9.5, weight: .semibold))
            Text(app).lineLimit(1)
        }
        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
        .padding(.leading, 6).padding(.trailing, 7).frame(height: 19)
        .background(Color(white: 0.08).opacity(0.66), in: Capsule())
        .frame(maxWidth: 140, alignment: .leading).fixedSize()
        .accessibilityLabel("Taken in \(app)")
    }
}

/// A coral pin count with a white ring, like the pins themselves.
struct PinCountBadge: View {
    let count: Int
    var small = false

    var body: some View {
        HStack(spacing: 2) {
            if !small { Image(systemName: "mappin").font(.system(size: 9, weight: .bold)) }
            Text("\(count)").monospacedDigit()
        }
        .font(.system(size: small ? 9 : 10.5, weight: .bold)).foregroundStyle(.white)
        .padding(.horizontal, small ? 4 : 6).frame(minWidth: small ? 15 : 19).frame(height: small ? 15 : 19)
        .background(Capsule().fill(FoveoTheme.accent).shadow(color: .black.opacity(0.3), radius: 3, y: 1.5))
        .overlay(Capsule().strokeBorder(.white, lineWidth: 1.5).padding(-1))
        .fixedSize()
        .accessibilityLabel("\(count) pin\(count == 1 ? "" : "s")")
    }
}

/// A dark badge saying something on the shot is hidden.
struct RedactionBadge: View {
    var size: CGFloat = 19

    var body: some View {
        RoundedRectangle(cornerRadius: 1.5).fill(.white).frame(width: size * 0.45, height: size * 0.24)
            .frame(width: size, height: size)
            .background(Color(white: 0.08).opacity(0.78), in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.3), lineWidth: 0.5))
            .help("Redacted")
            .accessibilityLabel("Redacted")
    }
}

/// "▶ 6.4s · 6 frames" over a recording.
struct VideoPill: View {
    let item: LibraryIndex.Item
    var frames = true
    var small = false
    @State private var duration: Double?

    var text: String {
        var parts = [duration.map(VideoEdits.stamp) ?? "Video"]
        if frames && !item.keyframes.isEmpty { parts.append("\(item.keyframes.count) frames") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Group {
            if small {
                HStack(spacing: 2) {
                    Image(systemName: "play.fill").font(.system(size: 6.5))
                    Text(duration.map(VideoEdits.stamp) ?? "Video")
                }
                .font(.system(size: 8.5, weight: .semibold, design: .monospaced)).foregroundStyle(.white)
                .padding(.horizontal, 4).frame(height: 14)
                .background(Color(white: 0.08).opacity(0.75), in: RoundedRectangle(cornerRadius: 3))
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill").font(.system(size: 8.5)).foregroundStyle(Color(white: 0.08))
                        .offset(x: 0.5).frame(width: 20, height: 20).background(.white, in: Circle())
                    Text(text).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(.white)
                .padding(.leading, 3).padding(.trailing, 10).frame(height: 26)
                .background(Color(white: 0.08).opacity(0.72), in: Capsule())
            }
        }
        .fixedSize()
        .task(id: item.url) {
            // A reused cell can move to another recording before this one's length arrives.
            let seconds = await VideoDurations.seconds(for: item.url)
            if !Task.isCancelled { duration = seconds }
        }
    }
}

/// A recording's timeline along the bottom of its card: white ticks for the keyframes that go to the agent,
/// coral for the pinned moments.
struct KeyframeTrack: View {
    let item: LibraryIndex.Item
    @State private var duration: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Color(white: 0.08).opacity(0.28)
                if let duration, duration > 0 {
                    if let last = item.pinTimes.max() {
                        FoveoTheme.accent.frame(width: width * min(1, last / duration))
                    }
                    ForEach(Array(item.keyframes.enumerated()), id: \.offset) { _, time in
                        Color.white.opacity(0.9).frame(width: 2, height: 5)
                            .offset(x: min(width - 2, max(0, width * time / duration - 1)), y: -1)
                    }
                }
            }
        }
        .frame(height: 3)
        .task(id: item.url) {
            // A reused cell can move to another recording before this one's length arrives.
            let seconds = await VideoDurations.seconds(for: item.url)
            if !Task.isCancelled { duration = seconds }
        }
        .accessibilityHidden(true)
    }
}

/// Recording lengths, read once per file.
@MainActor
enum VideoDurations {
    private static var cache: [String: Double] = [:]

    static func seconds(for url: URL) async -> Double? {
        let key = "\(url.path):\(url.modificationDate?.timeIntervalSinceReferenceDate ?? 0)"
        if let hit = cache[key] { return hit }
        guard let time = try? await AVURLAsset(url: url).load(.duration), time.seconds.isFinite, time.seconds > 0 else { return nil }
        cache[key] = time.seconds
        return time.seconds
    }
}

/// A filter pill over the grid, ink when on: "Videos 2".
private struct FilterPill: View {
    let title: String
    let count: Int
    let on: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                Text("\(count)").font(.system(size: 10, weight: .medium, design: .monospaced)).opacity(0.6)
            }
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(on ? FoveoTheme.onInk : hover ? FoveoTheme.ink : FoveoTheme.secondary)
            .padding(.horizontal, 11).frame(height: 26)
            .background(Capsule().fill(on ? FoveoTheme.ink : hover ? MacChrome.fill : .clear)
                .shadow(color: .black.opacity(on ? 0.25 : 0), radius: 4, y: 2))
            .overlay(Capsule().strokeBorder(on ? .clear : MacChrome.line2, lineWidth: 0.5))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.16), value: on)
        .accessibilityLabel("\(title), \(count)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

struct CaptureThumbnail: View {
    let item: LibraryIndex.Item
    let mode: ContentMode
    /// A sharper picture for the featured card.
    var large = false
    @State private var thumbnail: NSImage?

    var body: some View {
        Color.clear.overlay {
            if let thumbnail {
                Image(nsImage: thumbnail).resizable().aspectRatio(contentMode: mode)
            }
        }
        .clipped()
        .task(id: "\(item.hashValue)\(large)") {
            thumbnail = nil
            // A recording's pins and keyframes live beside it; only a still's edits are drawn into its picture.
            guard let url = item.kind == .video ? item.url : Export.url(for: item.url) else { return }
            let image = await Thumbnails.image(for: url, large: large)
            if !Task.isCancelled { thumbnail = image }
        }
    }
}


/// Small thumbnails for the library grid, made on this Mac and kept in memory.
@MainActor
enum Thumbnails {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 800
        return cache
    }()
    private static let size = CGSize(width: 260, height: 170)
    private static let largeSize = CGSize(width: 640, height: 400)

    static func image(for url: URL, large: Bool = false) async -> NSImage? {
        let key = "\(url.path):\(url.modificationDate?.timeIntervalSinceReferenceDate ?? 0):\(large)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: large ? largeSize : size, scale: 2,
                                                   representationTypes: .thumbnail)
        var image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
        if image == nil { image = await firstFrame(of: url, size: large ? largeSize : size) }
        guard let image else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    /// A recording's opening frame, for when Quick Look has no picture of it.
    private static func firstFrame(of url: URL, size: CGSize) async -> NSImage? {
        guard LibraryIndex.kind(of: url) == .video else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: size.width * 2, height: size.height * 2)
        guard let frame = try? await generator.image(at: .zero).image else { return nil }
        return NSImage(cgImage: frame, size: CGSize(width: frame.width, height: frame.height))
    }
}

@MainActor
enum LibraryActions {
    static func open(_ item: LibraryIndex.Item) {
        Log.library.info("library.item-open kind=\(item.kind.rawValue, privacy: .public)")
        ActivityLog.record(.libraryOpenItem, ["kind": item.kind.rawValue])
        let shot = Shot(url: item.url, created: item.created)
        if item.kind == .gif { Actions.edit(shot) }
        else { FoveoStudioWindow.edit(shot) }
    }

    static func openTitle(_ kind: LibraryIndex.Item.Kind) -> String {
        switch kind {
        case .still: "Annotate"
        case .video: "Review"
        case .gif: "Open"
        }
    }

    static func openSymbol(_ kind: LibraryIndex.Item.Kind) -> String {
        switch kind {
        case .still: "pencil.tip"
        case .video: "film.stack"
        case .gif: "play.rectangle"
        }
    }

    static func openHelp(_ kind: LibraryIndex.Item.Kind) -> String {
        switch kind {
        case .still: "Pin and annotate"
        case .video: "Pick keyframes, pin moments and redact"
        case .gif: "Open in its default app"
        }
    }

    /// Stills and recordings go to an agent (a recording as its keyframes). GIFs get Copy File and Reveal.
    static func canSend(_ items: [LibraryIndex.Item]) -> Bool {
        !items.isEmpty && items.allSatisfy { $0.kind != .gif }
    }

    static func reveal(_ items: [LibraryIndex.Item]) {
        guard Outside.allows("finder") else { return }
        NSWorkspace.shared.activateFileViewerSelecting(items.map(\.url))
    }

    static func star(_ items: [LibraryIndex.Item], keep: Bool, index: LibraryIndex) {
        for item in items {
            Usage.setKeep(item.url, keep)
            ShotStore.shared.fileChanged(item.url)
        }
        index.scheduleRescan()
    }

    static func addToStack(_ items: [LibraryIndex.Item]) {
        var added = 0
        for item in items.reversed() where ShotStore.shared.add(item.url, created: item.created) {
            added += 1
        }
        Log.actions.info("library.add-to-stack count=\(added)")
        ActivityLog.record(.libraryAddToStack, ["count": added])
    }

    @discardableResult
    static func copy(_ items: [LibraryIndex.Item]) -> Bool {
        if items.count == 1, let item = items.first {
            guard Clipboard.write(shot: Shot(url: item.url, created: item.created)) else { return false }
        } else {
            guard let exported = Export.urls(for: items.map(\.url)) else { return false }
            Clipboard.write(files: exported)
        }
        items.forEach { Usage.used($0.url, how: "library-copy") }
        Log.actions.info("library.copy count=\(items.count)")
        ActivityLog.record(.libraryCopy, ["count": items.count])
        return true
    }
}

@MainActor
enum LibraryMenu {
    static func make(for items: [LibraryIndex.Item], notify: @escaping (String) -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let noun = items.count == 1 ? "" : " \(items.count) Shots"
        if let one = items.count == 1 ? items.first : nil {
            menu.addItem(ClosureMenuItem(title: one.kind == .video ? "Review & Pin" : "Open") { LibraryActions.open(one) })
            if one.kind == .video {
                let shot = Shot(url: one.url, created: one.created, loadPreview: false)
                menu.addItem(ClosureMenuItem(title: "Open in Default App") { Actions.openInDefaultApp(shot) })
                menu.addItem(ClosureMenuItem(title: "Reveal in Finder") { Actions.reveal(shot) })
            }
        }
        menu.addItem(ClosureMenuItem(title: "Copy\(noun)") {
            notify(LibraryActions.copy(items) ? (items.count == 1 ? "Copied" : "Copied \(items.count) shots") : "Couldn't prepare images")
        })
        menu.addItem(ClosureMenuItem(title: "Put\(noun) Back on Stack") {
            LibraryActions.addToStack(items)
            notify("Put back on the stack")
        })
        return menu
    }
}
