import AppKit
import SwiftUI

struct StudioInbox: View {
    enum Filter: String, CaseIterable, Hashable {
        case open
        case resolved

        var title: String {
            switch self {
            case .open: "Open"
            case .resolved: "Resolved"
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
        default:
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
        let visible = Self.filterBatches(
            activity.recent,
            items: items,
            activity: activity,
            filter: state.inboxFilter,
            query: state.inboxQuery
        )
        let activeBatch = visible.first { $0.id == state.inboxSelectedID } ?? visible.first
        let (sections, showHeaders) = Self.groupedSections(visible)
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
                            .font(.callout)
                        Spacer()
                    }
                    .foregroundStyle(FoveoTheme.secondary)
                    .padding(.horizontal, 20).padding(.vertical, 8)
                    .background(FoveoTheme.panel)
                    Hairline()
                }
                if visible.isEmpty {
                    emptyState(compact: compact)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    HStack(spacing: 0) {
                        masterQueue(sections: sections, showHeaders: showHeaders, selected: activeBatch?.id, compact: compact)
                            .frame(width: compact ? 280 : 304)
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
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: visible.map(\.id)) { _, ids in
            if let current = state.inboxSelectedID, ids.contains(current) { return }
            state.inboxSelectedID = ids.first
        }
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

    private func header(compact: Bool) -> some View {
        let status = Self.statusLine(for: activity)
        return HStack(spacing: compact ? 10 : 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Inbox")
                    .font(FoveoTheme.title)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Button { SettingsWindowController.show(.connections) } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(status.ready ? FoveoTheme.accent : FoveoTheme.queued)
                            .frame(width: 6, height: 6)
                        Text(status.text)
                            .font(.callout)
                            .foregroundStyle(FoveoTheme.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .buttonStyle(.plain)
                .help("Settings → Connections")
            }

            Spacer(minLength: 6)

            if state.inboxFilter == .resolved && activity.resolvedCount > 0 {
                Button {
                    guard !clearingResolved else { return }
                    clearingResolved = true
                    Task {
                        defer { clearingResolved = false }
                        try? await activity.clearResolvedBatches()
                    }
                } label: {
                    Text("Clear resolved")
                }
                .buttonStyle(StudioButton(small: true))
                .disabled(clearingResolved)
                .help("Remove all resolved batches and their stored screenshots")
            }

            filterPills

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12.5))
                    .foregroundStyle(FoveoTheme.secondary)
                TextField("Search inbox", text: $state.inboxQuery)
                    .textFieldStyle(.plain)
                    .font(.callout)
                if !state.inboxQuery.isEmpty {
                    Button { state.inboxQuery = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(FoveoTheme.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .frame(minWidth: compact ? 136 : 170, maxWidth: compact ? 168 : 216)
            .studioCard(radius: 8)
        }
        .padding(.horizontal, compact ? 18 : 24)
        .frame(height: 68)
    }

    private var filterPills: some View {
        HStack(spacing: 2) {
            ForEach(Filter.allCases, id: \.self) { option in
                let selected = state.inboxFilter == option
                let count = option == .open ? activity.openCount : activity.resolvedCount
                Button {
                    state.inboxFilter = option
                } label: {
                    HStack(spacing: 6) {
                        Text(option.title)
                        if count > 0 { CountPill(count: count, prominent: selected && option == .open) }
                    }
                    .font(.callout.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? FoveoTheme.ink : FoveoTheme.secondary)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(selected ? FoveoTheme.card : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(selected ? FoveoTheme.line : .clear))
                    .shadow(color: selected ? .black.opacity(0.05) : .clear, radius: 1, y: 0.5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(FoveoTheme.panel, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(FoveoTheme.line))
    }

    private func masterQueue(
        sections: [DateSection],
        showHeaders: Bool,
        selected: String?,
        compact: Bool
    ) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(sections) { section in
                    if showHeaders {
                        Text(section.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(FoveoTheme.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.top, section.id == sections.first?.id ? 6 : 12)
                            .padding(.bottom, 3)
                    }
                    ForEach(section.batches) { batch in
                        InboxQueueRow(
                            batch: batch,
                            captures: activity.captures(for: batch, in: items),
                            activity: activity,
                            selected: selected == batch.id
                        ) {
                            state.inboxSelectedID = batch.id
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
        .background(FoveoTheme.panel.opacity(0.45))
    }

    @ViewBuilder
    private func emptyState(compact: Bool) -> some View {
        let searching = !state.inboxQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if activity.receiptsUnavailable && activity.recent.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(FoveoTheme.secondary)
                    .frame(width: 64, height: 58)
                    .studioCard(radius: 12)
                Text("Hub offline")
                    .font(.system(size: 18, weight: .semibold))
                Text("Can’t reach \(activity.location) right now. Foveo reconnects on its own.")
                    .font(.callout)
                    .foregroundStyle(FoveoTheme.secondary)
                    .frame(maxWidth: 360)
                Button("Open Connections") {
                    SettingsWindowController.show(.connections)
                }
                .buttonStyle(StudioButton(primary: true, small: true))
                .padding(.top, 4)
            }
            .multilineTextAlignment(.center)
            .padding(24)
        } else if searching {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(FoveoTheme.secondary)
                    .frame(width: 60, height: 54)
                    .studioCard(radius: 12)
                Text("No matching batches")
                    .font(.system(size: 18, weight: .semibold))
                Text("Try searching by pin note, batch ID, app, or page.")
                    .font(.callout)
                    .foregroundStyle(FoveoTheme.secondary)
                Button("Clear Search") { state.inboxQuery = "" }
                    .buttonStyle(StudioButton(small: true))
                    .padding(.top, 4)
            }
            .multilineTextAlignment(.center)
            .padding(24)
        } else if state.inboxFilter == .open {
            VStack(spacing: 13) {
                if activity.resolvedCount > 0 {
                    StatusDot(status: .resolved, size: 44)
                        .frame(width: 68, height: 60)
                } else {
                    Image(systemName: "tray")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(FoveoTheme.secondary)
                        .frame(width: 68, height: 60)
                        .studioCard(radius: 12)
                }
                Text(activity.resolvedCount > 0 ? "Inbox Zero" : "Nothing sent yet")
                    .font(FoveoTheme.title)
                if activity.resolvedCount > 0 {
                    Text("Nothing is waiting on your agent.")
                        .font(.callout)
                        .foregroundStyle(FoveoTheme.secondary)
                    HStack(spacing: 8) {
                        Button {
                            state.inboxFilter = .resolved
                        } label: {
                            HStack(spacing: 6) { Text("Resolved"); CountPill(count: activity.resolvedCount) }
                        }
                        .buttonStyle(StudioButton(small: true))

                        Button { FoveoStudioWindow.capture(.pin) } label: {
                            HStack(spacing: 6) {
                                Text("Capture & Pin")
                                Keycap(HotKeys.Key.pin.label)
                            }
                        }
                        .buttonStyle(StudioButton(small: true))
                    }
                    .padding(.top, 4)
                } else {
                    Text("Send a capture or pin a web page in Chrome. You’ll see when your agent reads and resolves it.")
                        .font(.callout)
                        .foregroundStyle(FoveoTheme.secondary)
                        .frame(maxWidth: 380)
                    Button { FoveoStudioWindow.capture(.pin) } label: {
                        HStack(spacing: 7) {
                            Text("Capture & Pin")
                            Keycap(HotKeys.Key.pin.label, inverted: true)
                        }
                    }
                    .buttonStyle(StudioButton(primary: true))
                    .padding(.top, 6)
                    if !activity.ready {
                        StudioConnection(activity: activity)
                            .frame(width: 190)
                    }
                }
            }
            .multilineTextAlignment(.center)
            .padding(24)
        } else {
            VStack(spacing: 12) {
                Image(systemName: "archivebox")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(FoveoTheme.secondary)
                    .frame(width: 64, height: 58)
                    .studioCard(radius: 12)
                Text("Nothing resolved yet")
                    .font(.system(size: 18, weight: .semibold))
                Text("Resolved batches stay here for 7 days.")
                    .font(.callout)
                    .foregroundStyle(FoveoTheme.secondary)
                if activity.openCount > 0 {
                    Button {
                        state.inboxFilter = .open
                    } label: {
                        HStack(spacing: 6) { Text("Open"); CountPill(count: activity.openCount) }
                    }
                    .buttonStyle(StudioButton(small: true))
                    .padding(.top, 4)
                }
            }
            .multilineTextAlignment(.center)
            .padding(24)
        }
    }

    private func edit(_ item: LibraryIndex.Item) {
        state.edit(Shot(url: item.url, created: item.created))
    }
}

private struct InboxQueueRow: View {
    let batch: BatchSummary
    let captures: [LibraryIndex.Item]
    let activity: InboxActivity
    let selected: Bool
    let select: () -> Void
    @State private var hover = false

    var body: some View {
        let headline = StudioInbox.headline(for: batch, captures: captures)
        let badge = StudioInbox.sourceBadge(for: batch, captures: captures)
        let shape = RoundedRectangle(cornerRadius: 8)
        Button(action: select) {
            HStack(alignment: .center, spacing: 10) {
                BatchSmallThumbnail(batch: batch, captures: captures, activity: activity)
                    .frame(width: 72, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(FoveoTheme.line))
                    .overlay(alignment: .bottomTrailing) {
                        StatusDot(status: batch.status, size: 12)
                            .background(Circle().fill(FoveoTheme.card).padding(-2))
                            .offset(x: 4, y: 4)
                    }

                VStack(alignment: .leading, spacing: 4) {
                    Text(headline)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(FoveoTheme.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    HStack(spacing: 5) {
                        Text(batch.label)
                        Text("·")
                        Text(batch.batchId)
                            .monospacedDigit()
                        Text("·")
                        Text(batch.pinCount > 0 ? "\(batch.pinCount) \(batch.pinCount == 1 ? "pin" : "pins")" : "Screenshot")
                            .monospacedDigit()
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        Text(badge)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(FoveoTheme.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(FoveoTheme.inset, in: RoundedRectangle(cornerRadius: 4))
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(FoveoTheme.secondary)
                    .lineLimit(1)
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, 9)
            .padding(.vertical, 8)
            .background(
                selected ? FoveoTheme.card : (hover ? FoveoTheme.ink.opacity(0.045) : .clear),
                in: shape
            )
            .overlay(shape.strokeBorder(selected ? FoveoTheme.line : .clear))
            .overlay(alignment: .leading) {
                if selected {
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(FoveoTheme.pin)
                        .frame(width: 3, height: 24)
                        .padding(.leading, 3)
                }
            }
            .shadow(color: selected ? .black.opacity(0.04) : .clear, radius: 1.5, y: 0.5)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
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
            FoveoTheme.panel
            if let first = captures.first {
                CaptureThumbnail(item: first, mode: .fill)
            } else if let image = activity.cachedThumbnail(for: batch.batchId) ?? loaded {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: StudioInbox.isBrowserBatch(batch, captures: captures) ? "globe" : "macwindow")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(FoveoTheme.tertiary)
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
        let headline = StudioInbox.headline(for: batch, captures: captures)
        let sourceTag = StudioInbox.sourceTag(for: batch, captures: captures)
        let pins = StudioInbox.displayPins(for: batch, captures: captures)
        let batchNote = batch.note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetName = batch.targetName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let actions = StudioInbox.inspectorActions(for: batch, captures: captures)

        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 7) {
                    HStack(spacing: 6) {
                        StatusDot(status: batch.status, size: 10)
                        Text(batch.reader.map { batch.status == .read ? "Reading · \($0)" : batch.label } ?? batch.label)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(FoveoTheme.ink)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(FoveoTheme.panel, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(FoveoTheme.line))
                    .fixedSize(horizontal: true, vertical: false)

                    Text(batch.batchId)
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(FoveoTheme.secondary)
                        .fixedSize(horizontal: true, vertical: false)

                    Text("·")
                        .foregroundStyle(FoveoTheme.tertiary)

                    Label(
                        sourceTag,
                        systemImage: StudioInbox.isBrowserBatch(batch, captures: captures) ? "globe" : "macwindow"
                    )
                    .font(.system(size: 12))
                    .foregroundStyle(FoveoTheme.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                    if !targetName.isEmpty {
                        Text("→ \(targetName)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(FoveoTheme.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2.5)
                            .background(FoveoTheme.inset, in: RoundedRectangle(cornerRadius: 5))
                            .layoutPriority(1)
                    }

                    Spacer(minLength: 0)
                }

                Text(headline)
                    .font(.system(size: compact ? 15 : 16, weight: .semibold))
                    .foregroundStyle(FoveoTheme.ink)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, compact ? 16 : 22)
            .padding(.vertical, compact ? 12 : 15)

            Hairline()

            ScrollView {
                VStack(alignment: .leading, spacing: compact ? 10 : 15) {
                    screenshotPreview

                    if !batchNote.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Note")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(FoveoTheme.tertiary)
                            Text(batchNote)
                                .font(.system(size: 13))
                                .foregroundStyle(FoveoTheme.ink)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(11)
                        .studioCard(radius: 9, fill: FoveoTheme.panel)
                    }

                    if !pins.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(pins.count == 1 ? "1 note" : "\(pins.count) notes")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(FoveoTheme.tertiary)
                                .monospacedDigit()

                            VStack(spacing: 6) {
                                ForEach(pins) { pin in
                                    HStack(alignment: .top, spacing: 10) {
                                        PinBadge(number: pin.number, size: 22, resolved: pin.status == "resolved")

                                        Text(pin.note.isEmpty ? "Pinned location (no note)" : pin.note)
                                            .font(.system(size: 13))
                                            .foregroundStyle(pin.note.isEmpty ? FoveoTheme.secondary : FoveoTheme.ink)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .padding(.top, 1)
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 9)
                                    .studioCard(radius: 8)
                                }
                            }
                        }
                    } else if batch.pinCount > 0 {
                        HStack(spacing: 8) {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(FoveoTheme.pin)
                            Text("\(batch.pinCount) \(batch.pinCount == 1 ? "pin" : "pins") attached to this batch.")
                                .font(.callout)
                                .foregroundStyle(FoveoTheme.secondary)
                        }
                        .padding(11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .studioCard(radius: 8, fill: FoveoTheme.panel)
                    }

                    Text(StudioInbox.timelineText(for: batch))
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(FoveoTheme.tertiary)
                        .padding(.top, 2)
                }
                .padding(.horizontal, compact ? 16 : 22)
                .padding(.vertical, compact ? 12 : 16)
            }

            Hairline()

            ViewThatFits(in: .horizontal) {
                footerBar(actions: actions, wide: true)
                footerBar(actions: actions, wide: false)
            }
            .padding(.horizontal, compact ? 14 : 20)
            .frame(height: 50)
            .background(FoveoTheme.panel)
        }
        .background(FoveoTheme.canvas)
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

    @ViewBuilder
    private var screenshotPreview: some View {
        let activeImage: NSImage? = if let first = captures.first {
            localPreview ?? InspectorPreviewCache.localImage(for: first)
        } else {
            activity.cachedThumbnail(for: batch.batchId) ?? bridgePreview
        }
        if let activeImage {
            ZStack(alignment: .bottomTrailing) {
                Image(nsImage: activeImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: compact ? 144 : 284)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .padding(6)

                if captures.count > 1 {
                    Text("\(captures.count) captures")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(FoveoTheme.ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .studioCard(radius: 6)
                        .padding(12)
                }
            }
            .frame(maxWidth: .infinity)
            .studioCard(radius: 10, fill: FoveoTheme.panel)
        } else if batch.hasThumbnail == true {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading screenshot…")
                    .font(.callout)
                    .foregroundStyle(FoveoTheme.secondary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: compact ? 110 : 150)
            .studioCard(radius: 10, fill: FoveoTheme.panel)
        } else {
            HStack(spacing: 8) {
                Image(systemName: StudioInbox.isBrowserBatch(batch, captures: captures) ? "globe" : "photo")
                    .foregroundStyle(FoveoTheme.tertiary)
                Text("No screenshot preview available for this batch.")
                    .font(.callout)
                    .foregroundStyle(FoveoTheme.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .studioCard(radius: 10, fill: FoveoTheme.panel)
        }
    }

    private var copyButton: some View {
        Button {
            Clipboard.write(string: batch.prompt)
            copied = batch.id
        } label: {
            Label(copied == batch.id ? "Copied" : "Copy", systemImage: copied == batch.id ? "checkmark" : "doc.on.doc")
        }
        .buttonStyle(StudioButton(small: true))
        .help("Copy the prompt for \(batch.batchId)")
        .accessibilityLabel("Copy")
    }

    private func footerBar(actions: StudioInbox.InspectorActions, wide: Bool) -> some View {
        HStack(spacing: wide ? 8 : 6) {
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

                copyButton

                if let first = captures.first {
                    Button { edit(first) } label: {
                        Label(wide ? "Open in Editor" : "Edit", systemImage: "pencil.tip")
                    }
                    .buttonStyle(StudioButton(small: true))
                    .help("Open in Editor")

                    if actions.extraCaptureCount > 0 {
                        Menu("+\(actions.extraCaptureCount)") {
                            ForEach(captures.dropFirst()) { item in
                                Button(item.shortName) { edit(item) }
                            }
                        }
                        .fixedSize()
                        .buttonStyle(StudioButton(small: true))
                    }
                }
            } else {
                if actions.hasSendAgain {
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
                        Label(sent == batch.id ? "Sent" : "Send Again",
                              systemImage: sent == batch.id ? "checkmark" : "paperplane")
                    }
                    .buttonStyle(StudioButton(primary: true, small: true))
                    .disabled(resending)
                    .help(resendError ?? "Send the saved screenshot and notes again as a new batch")
                }

                copyButton

                if let pageURL = actions.openPageURL {
                    Button {
                        if Outside.allows("open-page") {
                            NSWorkspace.shared.open(pageURL)
                        }
                    } label: {
                        Label("Open Page", systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(StudioButton(small: true))
                    .help(pageURL.absoluteString)
                }
            }

            Spacer(minLength: 4)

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
                    Label("Done", systemImage: "checkmark")
                }
                .buttonStyle(StudioButton(small: true))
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
                    Label("Reopen", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(StudioButton(small: true))
                .disabled(updatingStatus)
                .help("Move batch \(batch.batchId) back to Open")
            }
        }
    }
}
