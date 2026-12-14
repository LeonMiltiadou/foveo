import AppKit
import SwiftUI

struct StudioInbox: View {
    enum Filter: String, CaseIterable, Hashable {
        case open
        case resolved
        /// Both, as the Inbox shows them: Open above Resolved in one list.
        case all

        var title: String {
            switch self {
            case .open: "Open"
            case .resolved: "Resolved"
            case .all: "All"
            }
        }
    }

    enum DateBucket: String, Hashable {
        case today
        case yesterday
        case earlier

        var title: String {
            switch self {
            case .today: "Today"
            case .yesterday: "Yesterday"
            case .earlier: "Earlier"
            }
        }
    }

    struct DateSection: Identifiable, Equatable {
        let bucket: DateBucket
        let batches: [BatchSummary]
        var id: DateBucket { bucket }
        var title: String { bucket.title }
    }

    struct RowActions: Equatable {
        let hasCopyPrompt: Bool
        let hasSendAgain: Bool
        let hasOpenInEditor: Bool
        let extraCaptureCount: Int
    }

    struct InspectorActions: Equatable {
        let isMacCapture: Bool
        let hasSendAgain: Bool
        let hasCopyPrompt: Bool
        let hasOpenInEditor: Bool
        let extraCaptureCount: Int
        let openPageURL: URL?
        let canMarkDone: Bool
        let canReopen: Bool
    }

    /// Mac batches resend from their captures; any batch whose screenshot the Hub kept (Browser
    /// batches included) can be re-queued from that image and its notes.
    static func canSendAgain(_ batch: BatchSummary, captures: [LibraryIndex.Item]) -> Bool {
        !captures.isEmpty || batch.hasThumbnail == true
    }

    static func actions(for batch: BatchSummary, captures: [LibraryIndex.Item]) -> RowActions {
        RowActions(
            hasCopyPrompt: true,
            hasSendAgain: canSendAgain(batch, captures: captures),
            hasOpenInEditor: !captures.isEmpty,
            extraCaptureCount: max(0, captures.count - 1)
        )
    }

    static func inspectorActions(for batch: BatchSummary, captures: [LibraryIndex.Item]) -> InspectorActions {
        let hasLocal = !captures.isEmpty
        return InspectorActions(
            isMacCapture: hasLocal,
            hasSendAgain: canSendAgain(batch, captures: captures),
            hasCopyPrompt: true,
            hasOpenInEditor: hasLocal,
            extraCaptureCount: max(0, captures.count - 1),
            openPageURL: hasLocal ? nil : validWebURL(batch.pageUrl),
            canMarkDone: batch.status != .resolved,
            canReopen: batch.status == .resolved
        )
    }

    static func validWebURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              let url = components.url else { return nil }
        return url
    }

    static func statusLine(for activity: InboxActivity) -> (ready: Bool, text: String) {
        if activity.remote {
            if activity.ready {
                if activity.clients.isEmpty {
                    return (true, "Hub active · \(activity.location)")
                }
                return (true, "Hub active · \(activity.location) · \(activity.clients.joined(separator: ", "))")
            }
            return (false, "Hub offline · \(activity.location)")
        }
        if !activity.clients.isEmpty {
            return (true, "Hub active · " + activity.clients.joined(separator: ", "))
        }
        if activity.online && !activity.configuredAgents.isEmpty {
            return (true, "Hub active · " + activity.configuredAgents.joined(separator: ", "))
        }
        return (false, "Connect an agent")
    }

    private static func singleLine(_ text: String?) -> String? {
        guard let text else { return nil }
        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    static func headline(for batch: BatchSummary, captures: [LibraryIndex.Item]) -> String {
        if let pins = batch.pins {
            let sorted = pins.sorted { $0.number < $1.number }
            for pin in sorted {
                if let note = singleLine(pin.note) { return note }
            }
        }
        if let note = singleLine(batch.note) { return note }
        if let title = singleLine(batch.title) { return title }
        if let shortName = singleLine(captures.first?.shortName) { return shortName }
        let id = batch.batchId.hasPrefix("#") ? batch.batchId : "#\(batch.batchId)"
        return "Batch \(id)"
    }

    /// What a row and the detail call a batch: its page or window title, else its capture, else its first note.
    static func title(for batch: BatchSummary, captures: [LibraryIndex.Item]) -> String {
        singleLine(batch.title) ?? captures.first.flatMap { singleLine($0.title) } ?? headline(for: batch, captures: captures)
    }

    /// Who has it: the agent reading it, else the thread it was sent to.
    static func agent(for batch: BatchSummary) -> String? {
        batch.reader ?? singleLine(batch.targetName)
    }

    /// "3 pins · Claude Code · 2 min ago", with "1 of 2 done" while an agent works through it.
    /// Shorter forms drop the agent, then the "ago", so a narrow list never cuts a row off mid-word.
    static func rowSubtitle(for batch: BatchSummary, now: Date = Date(), agent showAgent: Bool = true,
                            ago: Bool = true, progress: Bool = true) -> String {
        var parts: [String] = []
        let count = batch.pins?.count ?? batch.pinCount
        if count > 0 { parts.append("\(count) pin\(count == 1 ? "" : "s")") } else { parts.append("Screenshot") }
        if progress, batch.status == .read, let pins = batch.pins, !pins.isEmpty {
            let done = pins.filter { $0.status == "resolved" }.count
            if done > 0 { parts.append("\(done) of \(pins.count) done") }
        }
        if showAgent, let agent = agent(for: batch) { parts.append(agent) }
        if let created = batch.createdDate { parts.append(RelativeStamp.text(for: created, now: now, suffix: ago)) }
        return parts.joined(separator: " · ")
    }

    /// The status phrase above the detail: "Not picked up yet", "Reading", "Resolved".
    static func statusPhrase(for batch: BatchSummary) -> String {
        switch batch.status {
        case .queued: "Not picked up yet"
        case .read: "Reading"
        case .resolved: "Resolved"
        }
    }

    static func isBrowserBatch(_ batch: BatchSummary, captures: [LibraryIndex.Item]) -> Bool {
        if let source = batch.source?.lowercased() {
            return source == "browser"
        }
        return captures.isEmpty && validWebURL(batch.pageUrl) != nil
    }

    static func sourceBadge(for batch: BatchSummary, captures: [LibraryIndex.Item]) -> String {
        isBrowserBatch(batch, captures: captures) ? "Browser" : "Mac"
    }

    static func sourceTag(for batch: BatchSummary, captures: [LibraryIndex.Item]) -> String {
        if isBrowserBatch(batch, captures: captures) {
            let fallback = batch.pageUrl.flatMap { LocalInboxStore.Snapshot.browserSourceLabel(url: $0, title: "") }
            if let label = singleLine(batch.sourceLabel) ?? singleLine(fallback) {
                return label.contains("·") ? label : "Browser · \(label)"
            }
            return "Browser"
        }
        let app = singleLine(batch.sourceLabel) ?? singleLine(captures.first?.source)
        if let app, app.lowercased() != "mac" {
            return app.hasPrefix("Mac ·") ? app : "Mac · \(app)"
        }
        return "Mac"
    }

    static func displayPins(for batch: BatchSummary, captures: [LibraryIndex.Item]) -> [BatchPin] {
        if let pins = batch.pins, !pins.isEmpty {
            return pins.sorted { $0.number < $1.number }
        }
        guard batch.pins == nil, !captures.isEmpty else { return [] }
        var derived = [BatchPin]()
        var number = 1
        for item in captures.sorted(by: { $0.created < $1.created }) {
            guard let markup = Markup.load(for: item.url) else { continue }
            for pin in markup.pins {
                derived.append(BatchPin(
                    id: "\(item.url.lastPathComponent)-\(number)",
                    number: number,
                    note: pin.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    status: batch.status == .resolved ? "resolved" : "open"
                ))
                number += 1
            }
        }
        return derived
    }

    static func matches(
        _ batch: BatchSummary,
        captures: [LibraryIndex.Item],
        filter: Filter,
        query: String
    ) -> Bool {
        switch filter {
        case .open where batch.status == .resolved:
            return false
        case .resolved where batch.status != .resolved:
            return false
        case .open, .resolved, .all:
            break
        }
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return true }
        let rawDigits = batch.batchId.hasPrefix("#") ? String(batch.batchId.dropFirst()) : batch.batchId
        var haystacks: [String?] = [
            headline(for: batch, captures: captures),
            batch.batchId,
            rawDigits,
            batch.title,
            batch.note,
            batch.sourceLabel,
            batch.pageUrl,
            batch.targetName,
            batch.readBy,
            batch.label,
            sourceBadge(for: batch, captures: captures),
            sourceTag(for: batch, captures: captures),
        ]
        if let pins = batch.pins {
            haystacks.append(contentsOf: pins.map(\.note))
        }
        for capture in captures {
            haystacks.append(capture.name)
            haystacks.append(capture.shortName)
            haystacks.append(capture.source)
        }
        return haystacks.contains { $0?.localizedStandardContains(search) == true }
    }

    static func filterBatches(
        _ batches: [BatchSummary],
        items: [LibraryIndex.Item],
        activity: InboxActivity,
        filter: Filter,
        query: String
    ) -> [BatchSummary] {
        batches.filter { batch in
            matches(batch, captures: activity.captures(for: batch, in: items), filter: filter, query: query)
        }
    }

    static func groupedSections(
        _ batches: [BatchSummary],
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> (sections: [DateSection], showHeaders: Bool) {
        guard !batches.isEmpty else { return ([], false) }
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now.addingTimeInterval(-86_400)
        var todayList = [BatchSummary]()
        var yesterdayList = [BatchSummary]()
        var earlierList = [BatchSummary]()
        var distinctDays = Set<DateComponents>()

        for batch in batches {
            if let date = batch.createdDate {
                distinctDays.insert(calendar.dateComponents([.year, .month, .day], from: date))
                if calendar.isDate(date, inSameDayAs: now) {
                    todayList.append(batch)
                } else if calendar.isDate(date, inSameDayAs: yesterday) {
                    yesterdayList.append(batch)
                } else {
                    earlierList.append(batch)
                }
            } else {
                distinctDays.insert(DateComponents(year: 0, month: 0, day: 0))
                earlierList.append(batch)
            }
        }

        var sections = [DateSection]()
        if !todayList.isEmpty { sections.append(DateSection(bucket: .today, batches: todayList)) }
        if !yesterdayList.isEmpty { sections.append(DateSection(bucket: .yesterday, batches: yesterdayList)) }
        if !earlierList.isEmpty { sections.append(DateSection(bucket: .earlier, batches: earlierList)) }
        let showHeaders = sections.count > 1 || distinctDays.count > 1 || (sections.first?.bucket != .today)
        return (sections, showHeaders)
    }

    static func timelineText(for batch: BatchSummary) -> String {
        func stamp(_ date: Date) -> String {
            date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        }
        var parts = [String]()
        if let created = batch.createdDate {
            parts.append("Sent \(stamp(created))")
        } else {
            parts.append("Sent")
        }
        if batch.status == .read || batch.readBy != nil || batch.readAt != nil {
            let reader = batch.reader.map { " · \($0)" } ?? ""
            if let read = batch.readDate {
                parts.append("Reading\(reader) \(stamp(read))")
            } else {
                parts.append("Reading\(reader)")
            }
        }
        if batch.status == .resolved {
            if let resolved = batch.resolvedDate {
                parts.append("Resolved \(stamp(resolved))")
            } else {
                parts.append("Resolved")
            }
        }
        return parts.joined(separator: " · ")
    }

    static func resendShots(for captures: [LibraryIndex.Item]) -> [Shot] {
        captures
            .sorted { $0.created < $1.created }
            .map { Shot(url: $0.url, created: $0.created, loadPreview: false) }
    }

    /// Re-queues a batch the Hub only has a screenshot for (a Browser batch) as a new batch, with
    /// the same notes in the same order.
    @MainActor
    static func resendStored(
        _ batch: BatchSummary,
        note: String = "",
        target: BridgeTarget? = nil,
        activity: InboxActivity,
        connect: (() throws -> BridgeClient)? = nil,
        board: NSPasteboard? = nil
    ) async -> SendPopover.Session.Outcome {
        guard batch.hasThumbnail == true else { return .failed("This batch has no saved screenshot to send") }
        do {
            let client = try await activity.hubClient(connect: connect)
            let png = try await client.thumbnailData(for: batch.batchId)
            let notes = (batch.pins ?? []).sorted { $0.number < $1.number }.map { (number: $0.number, note: $0.note) }
            let source = singleLine(batch.sourceLabel)?.replacingOccurrences(of: "Browser · ", with: "")
            let resent = try DesktopBatch(
                resending: png,
                appName: source ?? "Browser",
                windowTitle: singleLine(batch.title) ?? "",
                url: validWebURL(batch.pageUrl)?.absoluteString,
                note: note.isEmpty ? (batch.note ?? "") : note,
                pins: notes,
                target: target
            )
            let receipt = try await client.send(resent)
            Clipboard.write(string: receipt.prompt, to: board)
            NotificationCenter.default.post(name: .foveoBatchSent, object: nil)
            await activity.refreshNow(connect: connect)
            return .sent(receipt)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    @MainActor
    static func resend(
        captures: [LibraryIndex.Item],
        note: String = "",
        target: BridgeTarget? = nil,
        activity: InboxActivity,
        connect: (() throws -> BridgeClient)? = nil,
        readyLocal: (@MainActor () async throws -> BridgeClient)? = nil,
        store: LocalInboxStore? = nil,
        board: NSPasteboard? = nil
    ) async -> SendPopover.Session.Outcome {
        let shots = resendShots(for: captures)
        guard !shots.isEmpty else { return .failed("No captures to send") }
        let result = await SendToAI.deliver(
            shots: shots,
            note: note,
            target: target,
            connect: connect,
            readyLocal: readyLocal,
            store: store,
            board: board
        )
        if case .sent = result.outcome {
            await activity.refreshNow(connect: connect)
        }
        return result.outcome
    }


    let activity: InboxActivity
    let items: [LibraryIndex.Item]
    @Bindable var state: StudioState
    @State private var copied: String?
    @State private var sent: String?
    @State private var clearingResolved = false

    init(
        activity: InboxActivity,
        items: [LibraryIndex.Item],
        state: StudioState
    ) {
        self.activity = activity
        self.items = items
        self.state = state
    }

    var body: some View {
        let visible = Self.filterBatches(activity.recent, items: items, activity: activity, filter: .all,
                                         query: state.inboxQuery)
        let open = visible.filter { $0.status != .resolved }
        let resolved = visible.filter { $0.status == .resolved }
        let ordered = open + resolved
        let activeBatch = ordered.first { $0.id == state.inboxSelectedID } ?? ordered.first
        GeometryReader { geometry in
            let compact = geometry.size.width < 760 || geometry.size.height < 560
            VStack(alignment: .leading, spacing: 0) {
                header(compact: compact)
                Hairline()
                if activity.receiptsUnavailable {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.clockwise").font(.caption)
                        Text(activity.recent.isEmpty ? "Receipts unavailable. Retrying…" :
                                "Showing last known receipts. Retrying…")
                            .font(.system(size: 12))
                        Spacer()
                    }
                    .foregroundStyle(FoveoTheme.secondary)
                    .padding(.horizontal, 18).padding(.vertical, 7)
                    .background(MacChrome.fill)
                    Hairline()
                }
                if ordered.isEmpty {
                    emptyState(compact: compact)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(spacing: 0) {
                        list(open: open, resolved: resolved, selected: activeBatch?.id)
                            .frame(width: compact ? 280 : 330)
                        Hairline(vertical: true)
                        if let activeBatch {
                            InboxDetailInspector(
                                batch: activeBatch,
                                captures: activity.captures(for: activeBatch, in: items),
                                activity: activity,
                                compact: compact,
                                copied: $copied,
                                sent: $sent,
                                edit: edit
                            )
                            .id(activeBatch.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: ordered.map(\.id)) { _, ids in
            if let current = state.inboxSelectedID, ids.contains(current) { return }
            state.inboxSelectedID = ids.first
        }
        .onChange(of: state.inboxRefreshRequest) { Task { await activity.refreshNow() } }
        .onChange(of: activity.destination) {
            copied = nil
            sent = nil
            state.inboxSelectedID = nil
        }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
        .task(id: sent) {
            guard sent != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { sent = nil }
        }
    }

    private var subtitle: String {
        let open = activity.openCount
        if activity.recent.isEmpty { return "Inbox" }
        return open == 0 ? "Inbox · all caught up" : "Inbox · \(open) open"
    }

    private func header(compact: Bool) -> some View {
        ChromeTopBar(subtitle: subtitle) {
            ChromeSearchField(prompt: "Search notes", text: $state.inboxQuery, width: compact ? 150 : 200,
                              focusRequest: state.searchFocusRequest)
            if activity.resolvedCount > 0 {
                Button {
                    guard !clearingResolved else { return }
                    clearingResolved = true
                    Task {
                        defer { clearingResolved = false }
                        try? await activity.clearResolvedBatches()
                    }
                } label: {
                    Text(compact ? "Clear" : "Clear resolved")
                }
                .buttonStyle(StudioButton(ghost: true))
                .disabled(clearingResolved)
                .help("Remove all resolved batches and their stored screenshots")
            }
            CaptureSplitButton(capture: FoveoStudioWindow.capture, compact: compact)
        }
    }

    private func list(open: [BatchSummary], resolved: [BatchSummary], selected: String?) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !open.isEmpty {
                    SectionLabel("Open", faint: true).padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 6)
                    ForEach(open) { row($0, selected: selected) }
                }
                if !resolved.isEmpty {
                    SectionLabel("Resolved", faint: true).padding(.horizontal, 10)
                        .padding(.top, open.isEmpty ? 10 : 16).padding(.bottom, 6)
                    ForEach(resolved) { row($0, selected: selected) }
                }
            }
            .padding(8)
        }
    }

    private func row(_ batch: BatchSummary, selected: String?) -> some View {
        InboxQueueRow(batch: batch, captures: activity.captures(for: batch, in: items), activity: activity,
                      selected: selected == batch.id) {
            state.inboxSelectedID = batch.id
        }
    }

    @ViewBuilder
    private func emptyState(compact: Bool) -> some View {
        let searching = !state.inboxQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if activity.receiptsUnavailable && activity.recent.isEmpty {
            InboxZero(title: "Hub offline",
                      message: "Can’t reach \(activity.location) right now. Foveo reconnects on its own.",
                      art: false) {
                Button("Open Connections") { SettingsWindowController.show(.connections) }
                    .buttonStyle(StudioButton())
            }
        } else if searching {
            InboxZero(title: "No notes match", message: "Search covers titles, pin notes, apps and pages.", art: false) {
                Button("Clear Search") { state.inboxQuery = "" }.buttonStyle(StudioButton())
            }
        } else {
            InboxZero(title: "Inbox zero",
                      message: activity.resolvedCount > 0 || !activity.recent.isEmpty
                        ? "Every pin has been resolved. New feedback you send to an agent lands here until it’s done."
                        : "Send a capture or pin a web page in your browser. It lands here until your agent resolves it.",
                      art: true) {
                VStack(spacing: 10) {
                    Button { FoveoStudioWindow.capture(.pin) } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "mappin.and.ellipse")
                            Text("Capture & Pin")
                            Keycap(HotKeys.Key.pin.label)
                        }
                    }
                    .buttonStyle(StudioButton())
                    if !activity.ready { StudioConnection(activity: activity).frame(width: 190) }
                }
            }
        }
    }

    private func edit(_ item: LibraryIndex.Item) {
        state.edit(Shot(url: item.url, created: item.created))
    }
}

/// The Inbox's empty picture: stacked cards and a resolved pin, a title, one line, one action.
private struct InboxZero<Action: View>: View {
    let title: String
    let message: String
    let art: Bool
    @ViewBuilder let action: Action

    var body: some View {
        VStack(spacing: 0) {
            if art { ZeroArt(resolved: true).padding(.bottom, 22) }
            Text(title).font(.system(size: 17, weight: .semibold))
            Text(message).font(.system(size: 13)).foregroundStyle(FoveoTheme.secondary)
                .frame(maxWidth: 300).padding(.top, 6).padding(.bottom, 18)
            action
        }
        .multilineTextAlignment(.center)
        .padding(30)
    }
}

/// One Inbox row: the status ring, a crisp thumbnail, the title and "3 pins · Claude Code · 2 min ago".
private struct InboxQueueRow: View {
    let batch: BatchSummary
    let captures: [LibraryIndex.Item]
    let activity: InboxActivity
    let selected: Bool
    let select: () -> Void
    @State private var hover = false

    private func subtitle(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary).monospacedDigit().fixedSize()
    }

    var body: some View {
        let resolved = batch.status == .resolved
        Button(action: select) {
            HStack(spacing: 11) {
                StatusDot(status: batch.status, size: 14)
                BatchSmallThumbnail(batch: batch, captures: captures, activity: activity)
                    .frame(width: 76, height: 47.5)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(MacChrome.line2, lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 1) {
                    Text(StudioInbox.title(for: batch, captures: captures))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(resolved ? FoveoTheme.secondary : FoveoTheme.ink)
                    ViewThatFits(in: .horizontal) {
                        subtitle(StudioInbox.rowSubtitle(for: batch))
                        subtitle(StudioInbox.rowSubtitle(for: batch, ago: false))
                        subtitle(StudioInbox.rowSubtitle(for: batch, agent: false))
                        subtitle(StudioInbox.rowSubtitle(for: batch, agent: false, ago: false))
                        Text(StudioInbox.rowSubtitle(for: batch, agent: false, ago: false, progress: false))
                            .font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary).monospacedDigit()
                    }
                }
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            .background(selected ? MacChrome.selection : hover ? MacChrome.fill : .clear, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(StudioInbox.headline(for: batch, captures: captures))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct BatchSmallThumbnail: View {
    let batch: BatchSummary
    let captures: [LibraryIndex.Item]
    let activity: InboxActivity
    @State private var loaded: NSImage?

    var body: some View {
        ZStack {
            Color.white
            if let first = captures.first {
                CaptureThumbnail(item: first, mode: .fill)
            } else if let image = activity.cachedThumbnail(for: batch.batchId) ?? loaded {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                MacChrome.fill2
                Image(systemName: StudioInbox.isBrowserBatch(batch, captures: captures) ? "globe" : "macwindow")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(MacChrome.faint)
            }
        }
        .task(id: "\(activity.destination)|\(batch.batchId)|\(batch.hasThumbnail == true)") {
            guard captures.isEmpty else { return }
            if let hit = activity.cachedThumbnail(for: batch.batchId) {
                loaded = hit
                return
            }
            loaded = nil
            let fetched = await activity.loadThumbnail(for: batch)
            if !Task.isCancelled { loaded = fetched }
        }
    }
}

@MainActor
private enum InspectorPreviewCache {
    static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 48
        return cache
    }()

    static func localImage(for item: LibraryIndex.Item) -> NSImage? {
        let key = "\(item.url.path):\(item.url.modificationDate?.timeIntervalSinceReferenceDate ?? 0):\(item.annotated)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let url = Export.url(for: item.url), let image = NSImage(contentsOf: url) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}

/// The selected batch: its title and one status line, quiet actions with a coral Resolve on the right,
/// a spacious preview, then the numbered notes as plain rows.
private struct InboxDetailInspector: View {
    let batch: BatchSummary
    let captures: [LibraryIndex.Item]
    let activity: InboxActivity
    let compact: Bool
    @Binding var copied: String?
    @Binding var sent: String?
    let edit: (LibraryIndex.Item) -> Void
    @State private var showingSend = false
    @State private var bridgePreview: NSImage?
    @State private var localPreview: NSImage?
    @State private var updatingStatus = false
    @State private var resending = false
    @State private var resendError: String?

    var body: some View {
        let pins = StudioInbox.displayPins(for: batch, captures: captures)
        let batchNote = batch.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let actions = StudioInbox.inspectorActions(for: batch, captures: captures)

        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Title and actions share a row when they fit; otherwise the actions sit under the status line.
                ViewThatFits(in: .horizontal) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 12) {
                            headline.lineLimit(1).fixedSize()
                            Spacer(minLength: 0)
                            actionBar(actions, labels: true)
                        }
                        status
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 12) {
                            headline.lineLimit(1).fixedSize()
                            Spacer(minLength: 0)
                            actionBar(actions, labels: false)
                        }
                        status
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        headline.lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        status
                        actionBar(actions, labels: false).padding(.top, 6)
                    }
                }
                .padding(.bottom, 14)

                screenshotPreview

                VStack(alignment: .leading, spacing: 0) {
                    if !batchNote.isEmpty {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: "text.bubble").font(.system(size: 13))
                                .foregroundStyle(MacChrome.faint).frame(width: 24, height: 20)
                            Text(batchNote).font(.system(size: 13)).foregroundStyle(FoveoTheme.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.vertical, 12).padding(.horizontal, 2)
                    }
                    if !pins.isEmpty {
                        ForEach(Array(pins.enumerated()), id: \.element.id) { offset, pin in
                            if offset > 0 || !batchNote.isEmpty { Hairline() }
                            let done = pin.status == "resolved"
                            HStack(alignment: .top, spacing: 12) {
                                PinBadge(number: pin.number, resolved: done)
                                Text(pin.note.isEmpty ? "Pinned location (no note)" : pin.note)
                                    .font(.system(size: 13))
                                    .foregroundStyle(pin.note.isEmpty || done ? FoveoTheme.secondary : FoveoTheme.ink)
                                    .lineSpacing(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.top, 2)
                            }
                            .padding(.vertical, 12).padding(.horizontal, 2)
                        }
                    } else if batch.pinCount > 0 {
                        Text("\(batch.pinCount) \(batch.pinCount == 1 ? "pin" : "pins") attached to this batch.")
                            .font(.system(size: 13)).foregroundStyle(FoveoTheme.secondary)
                            .padding(.vertical, 12).padding(.horizontal, 2)
                    }
                }
                .padding(.top, 8)

                Text(StudioInbox.timelineText(for: batch))
                    .font(.system(size: 11)).monospacedDigit().foregroundStyle(MacChrome.faint)
                    .padding(.top, 10)
            }
            .padding(.horizontal, compact ? 18 : 24)
            .padding(.top, compact ? 16 : 20).padding(.bottom, 28)
        }
        .task(id: "\(activity.destination)|\(batch.batchId)|\(captures.first?.url.path ?? "")|\(batch.hasThumbnail == true)") {
            if let first = captures.first {
                localPreview = InspectorPreviewCache.localImage(for: first)
                bridgePreview = nil
            } else {
                localPreview = nil
                if let cached = activity.cachedThumbnail(for: batch.batchId) {
                    bridgePreview = cached
                } else {
                    bridgePreview = nil
                    let loaded = await activity.loadThumbnail(for: batch)
                    if !Task.isCancelled { bridgePreview = loaded }
                }
            }
        }
    }

    private var headline: Text {
        Text(StudioInbox.title(for: batch, captures: captures)).font(.system(size: 17, weight: .semibold))
    }

    /// The whole status line or a shorter one, never cut off mid-word.
    private var status: some View {
        ViewThatFits(in: .horizontal) {
            meta(agent: true, time: true)
            meta(agent: false, time: true)
            meta(agent: false, time: false)
        }
    }

    /// "◐ Reading · Claude Code · 2 min ago" on one calm line.
    private func meta(agent: Bool, time: Bool) -> some View {
        let color: Color = switch batch.status {
        case .queued: FoveoTheme.secondary
        case .read: MacChrome.coralText
        case .resolved: FoveoTheme.ready
        }
        var rest: [String] = []
        if agent, batch.status == .queued {
            rest.append("Sent to \(StudioInbox.agent(for: batch) ?? activity.location)")
        } else if agent, let name = StudioInbox.agent(for: batch) {
            rest.append(name)
        }
        if time, let created = batch.createdDate { rest.append(RelativeStamp.text(for: created)) }
        return HStack(spacing: 6) {
            HStack(spacing: 5) {
                StatusDot(status: batch.status, size: 12)
                Text(StudioInbox.statusPhrase(for: batch)).fontWeight(.semibold).foregroundStyle(color)
            }
            .fixedSize()
            ForEach(rest, id: \.self) { part in
                Text("·").foregroundStyle(MacChrome.faint)
                Text(part).foregroundStyle(FoveoTheme.secondary).lineLimit(1)
            }
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .fixedSize()
    }

    @ViewBuilder
    private func actionBar(_ actions: StudioInbox.InspectorActions, labels: Bool) -> some View {
        HStack(spacing: 6) {
            if let first = captures.first {
                Button { edit(first) } label: {
                    if labels { Label("Open", systemImage: "pencil") } else { Image(systemName: "pencil") }
                }
                .buttonStyle(StudioButton(ghost: true))
                .help("Open in the editor")
                .accessibilityLabel("Open in Editor")
            } else if let pageURL = actions.openPageURL {
                Button {
                    if Outside.allows("open-page") { NSWorkspace.shared.open(pageURL) }
                } label: {
                    if labels { Label("Open Page", systemImage: "arrow.up.right.square") }
                    else { Image(systemName: "arrow.up.right.square") }
                }
                .buttonStyle(StudioButton(ghost: true))
                .help(pageURL.absoluteString)
                .accessibilityLabel("Open Page")
            }

            if actions.isMacCapture {
                SendToAI(
                    shots: StudioInbox.resendShots(for: captures),
                    placement: .inbox,
                    showing: $showingSend,
                    confirmed: sent == batch.id,
                    onSent: { _, _ in
                        sent = batch.id
                        Task { await activity.refreshNow() }
                    }
                )
            } else if actions.hasSendAgain {
                Button {
                    guard !resending else { return }
                    resending = true
                    resendError = nil
                    let current = batch
                    Task {
                        defer { resending = false }
                        switch await StudioInbox.resendStored(current, activity: activity) {
                        case .sent: sent = current.id
                        case .failed(let message): resendError = message
                        case .copiedFallback: break
                        }
                    }
                } label: {
                    Label(sent == batch.id ? "Sent" : "Send Again", systemImage: sent == batch.id ? "checkmark" : "paperplane")
                }
                .buttonStyle(StudioButton(ghost: true))
                .disabled(resending)
                .help(resendError ?? "Send the saved screenshot and notes again as a new batch")
            }

            if labels {
                copyButton
            }
            if !labels || actions.extraCaptureCount > 0 {
                Menu {
                    if !labels {
                        Button(copied == batch.id ? "Copied" : "Copy") {
                            Clipboard.write(string: batch.prompt)
                            copied = batch.id
                        }
                    }
                    if actions.extraCaptureCount > 0 {
                        Section("Other captures in this batch") {
                            ForEach(captures.dropFirst()) { item in
                                Button(item.title) { edit(item) }
                            }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 13)).foregroundStyle(FoveoTheme.secondary)
                        .frame(width: 26, height: 28).contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("More")
                .accessibilityLabel("More actions")
            }

            if actions.canMarkDone {
                Button {
                    guard !updatingStatus else { return }
                    updatingStatus = true
                    let id = batch.batchId
                    Task {
                        defer { updatingStatus = false }
                        try? await activity.resolveBatch(id)
                    }
                } label: {
                    Label("Resolve", systemImage: "checkmark")
                }
                .buttonStyle(StudioButton(primary: true))
                .disabled(updatingStatus)
                .help("Mark batch \(batch.batchId) as resolved")
            } else if actions.canReopen {
                Button {
                    guard !updatingStatus else { return }
                    updatingStatus = true
                    let id = batch.batchId
                    Task {
                        defer { updatingStatus = false }
                        try? await activity.reopenBatch(id)
                    }
                } label: {
                    Text("Reopen")
                }
                .buttonStyle(StudioButton())
                .disabled(updatingStatus)
                .help("Move batch \(batch.batchId) back to Open")
            }
        }
        .fixedSize()
    }

    private var copyButton: some View {
        Button {
            Clipboard.write(string: batch.prompt)
            copied = batch.id
        } label: {
            Label(copied == batch.id ? "Copied" : "Copy", systemImage: copied == batch.id ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(StudioButton(ghost: true))
        .help("Copy the prompt for \(batch.batchId)")
        .accessibilityLabel("Copy")
    }

    @ViewBuilder
    private var screenshotPreview: some View {
        let activeImage: NSImage? = if let first = captures.first {
            localPreview ?? InspectorPreviewCache.localImage(for: first)
        } else {
            activity.cachedThumbnail(for: batch.batchId) ?? bridgePreview
        }
        if let activeImage {
            Image(nsImage: activeImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MacChrome.line2, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.22), radius: 12, y: 6)
                .frame(maxWidth: .infinity, maxHeight: compact ? 220 : 420)
                .overlay(alignment: .bottomTrailing) {
                    if captures.count > 1 {
                        Text("\(captures.count) captures")
                            .font(.system(size: 10.5, weight: .medium)).monospacedDigit()
                            .padding(.horizontal, 8).padding(.vertical, 3.5)
                            .background(MacChrome.raised, in: Capsule())
                            .overlay(Capsule().strokeBorder(MacChrome.line2, lineWidth: 0.5))
                            .padding(10)
                    }
                }
        } else {
            HStack(spacing: 8) {
                if batch.hasThumbnail == true {
                    ProgressView().controlSize(.small)
                    Text("Loading screenshot…")
                } else {
                    Image(systemName: StudioInbox.isBrowserBatch(batch, captures: captures) ? "globe" : "photo")
                        .foregroundStyle(MacChrome.faint)
                    Text("No screenshot preview for this batch.")
                }
            }
            .font(.system(size: 12.5)).foregroundStyle(FoveoTheme.secondary)
            .frame(maxWidth: .infinity).frame(height: compact ? 110 : 150)
            .background(MacChrome.fill, in: RoundedRectangle(cornerRadius: 10))
        }
    }
}
