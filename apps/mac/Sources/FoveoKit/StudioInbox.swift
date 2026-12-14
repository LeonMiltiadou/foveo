import AppKit
import SwiftUI

struct StudioInbox: View {
    struct RowActions: Equatable {
        let hasCopyPrompt: Bool
        let hasSendAgain: Bool
        let hasOpenInEditor: Bool
        let extraCaptureCount: Int
    }

    static func actions(for batch: BatchSummary, captures: [LibraryIndex.Item]) -> RowActions {
        RowActions(
            hasCopyPrompt: true,
            hasSendAgain: !captures.isEmpty,
            hasOpenInEditor: !captures.isEmpty,
            extraCaptureCount: max(0, captures.count - 1)
        )
    }

    static func resendShots(for captures: [LibraryIndex.Item]) -> [Shot] {
        captures
            .sorted { $0.created < $1.created }
            .map { Shot(url: $0.url, created: $0.created, loadPreview: false) }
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
    let state: StudioState
    @State private var copied: String?
    @State private var sent: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("AI Inbox").font(FoveoTheme.title)
                    HStack(spacing: 6) {
                        Circle().fill(activity.clients.isEmpty ? FoveoTheme.queued : FoveoTheme.ready).frame(width: 6, height: 6)
                        Text(activity.clients.isEmpty ? "No AI clients connected" :
                                "Connected: " + activity.clients.joined(separator: ", "))
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Button { state.navigate(.settings, section: .connections) } label: {
                    Label("Connections", systemImage: "slider.horizontal.3")
                }.buttonStyle(StudioButton(small: true))
            }.padding(.horizontal, 24).frame(height: 68)
            Hairline()
            if activity.receiptsUnavailable {
                Label(activity.recent.isEmpty ? "Receipts unavailable. Retrying…" :
                        "Showing last known receipts. Retrying…", systemImage: "arrow.clockwise")
                    .foregroundStyle(.secondary).padding(20)
            }
            if activity.recent.isEmpty {
                if activity.receiptsUnavailable { Spacer() }
                else {
                    StudioEmpty(inbox: true, activity: activity, state: state)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(activity.recent) { batch in
                            InboxReceiptRow(
                                batch: batch,
                                captures: activity.captures(for: batch, in: items),
                                activity: activity,
                                copied: $copied,
                                sent: $sent,
                                edit: edit
                            )
                            Hairline()
                        }
                    }.padding(.horizontal, 24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: activity.destination) {
            copied = nil
            sent = nil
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

    private func edit(_ item: LibraryIndex.Item) {
        state.edit(Shot(url: item.url, created: item.created))
    }
}

private struct InboxReceiptRow: View {
    let batch: BatchSummary
    let captures: [LibraryIndex.Item]
    let activity: InboxActivity
    @Binding var copied: String?
    @Binding var sent: String?
    let edit: (LibraryIndex.Item) -> Void
    @State private var showingSend = false

    var body: some View {
        let rowActions = StudioInbox.actions(for: batch, captures: captures)
        HStack(spacing: 18) {
            Group {
                if let first = captures.first {
                    CaptureThumbnail(item: first, mode: .fit)
                } else {
                    Image(systemName: "tray.full").font(.largeTitle).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: 156, height: 100)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .studioCard(radius: 8)

            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(captures.first?.shortName ?? batch.title ?? "Batch \(batch.batchId)")
                        .font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    StatusLabel(title: batch.label, color: batch.statusColor).layoutPriority(1)
                }
                HStack(spacing: 6) {
                    if !captures.isEmpty || batch.title != nil {
                        Text(batch.batchId).monospacedDigit()
                        Text("·")
                    }
                    if batch.pinCount > 0 {
                        Label("\(batch.pinCount) \(batch.pinCount == 1 ? "pin" : "pins")", systemImage: "pin")
                    } else {
                        Text("Screenshot")
                    }
                    if let date = batch.createdDate {
                        Text("·")
                        Text(date, format: .dateTime.day().month().hour().minute())
                    }
                }.foregroundStyle(.secondary).font(.callout).lineLimit(1)

                HStack(spacing: 8) {
                    if rowActions.hasSendAgain {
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
                    }
                    if rowActions.hasCopyPrompt {
                        Button {
                            Clipboard.write(string: batch.prompt)
                            copied = batch.id
                        } label: {
                            Label(copied == batch.id ? "Copied" : "Copy Prompt",
                                  systemImage: copied == batch.id ? "checkmark" : "doc.on.doc")
                        }
                    }
                    if rowActions.hasOpenInEditor, let first = captures.first {
                        Button { edit(first) } label: { Label("Open in Editor", systemImage: "pencil.tip") }
                        if rowActions.extraCaptureCount > 0 {
                            Menu("+\(rowActions.extraCaptureCount)") {
                                ForEach(captures.dropFirst()) { item in
                                    Button(item.shortName) { edit(item) }
                                }
                            }.fixedSize()
                        }
                    }
                }
                .buttonStyle(StudioButton(small: true))
                .padding(.top, 2)
            }
        }.padding(.vertical, 20)
    }
}
