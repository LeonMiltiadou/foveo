import SwiftUI

struct StudioInbox: View {
    let activity: InboxActivity
    let items: [LibraryIndex.Item]
    let state: StudioState
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 7) {
                    Text("AI Inbox").font(.title.bold())
                    HStack(spacing: 6) {
                        Circle().fill(activity.clients.isEmpty ? Color.orange : .green).frame(width: 7, height: 7)
                        Text(activity.clients.isEmpty ? "No AI clients connected" :
                                "Connected: " + activity.clients.joined(separator: ", "))
                            .foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                Button { state.navigate(.settings, section: .bridge) } label: {
                    Label("AI & Chrome", systemImage: "slider.horizontal.3")
                }.buttonStyle(StudioButton(small: true))
            }.padding(24)
            Divider()
            if activity.receiptsUnavailable {
                Label(activity.recent.isEmpty ? "Receipts unavailable. Retrying…" :
                        "Showing last known receipts. Retrying…", systemImage: "arrow.clockwise")
                    .foregroundStyle(.orange).padding(20)
            }
            if activity.recent.isEmpty {
                if activity.receiptsUnavailable { Spacer() }
                else {
                    StudioEmpty(inbox: true, activity: activity, state: state)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(activity.recent) { batch in
                            receipt(batch, captures: activity.captures(for: batch, in: items))
                        }
                    }.padding(22)
                }
            }
        }
        .onChange(of: activity.destination) { copied = nil }
        .task(id: copied) {
            guard copied != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = nil }
        }
    }

    private func receipt(_ batch: BatchSummary, captures: [LibraryIndex.Item]) -> some View {
        let color = batch.status == .resolved ? Color.green : batch.status == .read ? FoveoTheme.cyan : .orange
        return HStack(spacing: 18) {
            Group {
                if let first = captures.first {
                    CaptureThumbnail(item: first, mode: .fit)
                } else {
                    Image(systemName: "tray.full").font(.largeTitle).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(width: 145, height: 95).clipShape(RoundedRectangle(cornerRadius: 8))
                .studioCard(radius: 8)
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(captures.first?.shortName ?? batch.title ?? "Batch \(batch.batchId)")
                        .font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(batch.label).font(.callout.weight(.medium)).lineLimit(1)
                        .foregroundStyle(color).padding(.horizontal, 10).frame(height: 25)
                        .background(color.opacity(0.12), in: Capsule()).layoutPriority(1)
                }
                HStack(spacing: 8) {
                    if !captures.isEmpty || batch.title != nil { Text(batch.batchId) }
                    Label("\(batch.pinCount) \(batch.pinCount == 1 ? "pin" : "pins")", systemImage: "pin")
                    Text("·")
                    Text(activity.location).truncationMode(.middle)
                    if let date = batch.createdDate {
                        Text("·")
                        Text(date, format: .dateTime.day().month().hour().minute())
                    }
                }.foregroundStyle(.secondary).font(.callout).lineLimit(1)
                HStack {
                    Button {
                        Clipboard.write(string: batch.prompt)
                        copied = batch.id
                    } label: {
                        Label(copied == batch.id ? "Copied" : "Copy Prompt",
                              systemImage: copied == batch.id ? "checkmark" : "doc.on.doc")
                    }
                    if let first = captures.first {
                        Button { edit(first) } label: { Label("Open in Editor", systemImage: "pencil.tip") }
                        if captures.count > 1 {
                            Menu("+\(captures.count - 1)") {
                                ForEach(captures.dropFirst()) { item in
                                    Button(item.shortName) { edit(item) }
                                }
                            }.fixedSize()
                        }
                    }
                }.buttonStyle(StudioButton(small: true)).padding(.top, 4)
            }
        }.padding(16).studioCard(fill: FoveoTheme.panel)
    }

    private func edit(_ item: LibraryIndex.Item) {
        state.edit(Shot(url: item.url, created: item.created))
    }
}
