import AppKit
import SwiftUI

/// One card: the thumbnail, a little info chip, and the controls that appear while you point at it.
struct ShotCard: View {
    @ObservedObject var shot: Shot
    let store: ShotStore
    @State private var hovering: Bool
    @State private var sending = false

    /// `hovering` starts a card already showing its buttons, for rendering demos of it.
    init(shot: Shot, store: ShotStore, hovering: Bool = false) {
        self.shot = shot
        self.store = store
        _hovering = State(initialValue: hovering)
    }

    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial)
            Rectangle().fill(FoveoTheme.canvas.opacity(0.84))

            if let image = shot.thumbnail {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .padding(5)
                    .shadow(color: .black.opacity(0.2), radius: 3, y: 1)
            } else {
                ProgressView().controlSize(.small)
            }

            DragSurface(
                shot: shot,
                onClick: { Actions.edit(shot) },
                onDropped: { op in
                    if op.contains(.delete) {
                        ActivityLog.via("drag") { store.trash(shot) }
                    } else {
                        Usage.used(shot.url, how: "drag")
                        ActivityLog.record(.drag, Actions.activityDetails(for: shot))
                        store.dismiss(shot)
                    }
                },
                onHover: { h in
                    withAnimation(.easeOut(duration: 0.14)) { hovering = h }
                }
            )

            if hovering || sending {
                CardControls(shot: shot, store: store, sending: $sending)
                    .transition(.opacity)
            } else {
                InfoChip(shot: shot)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(10)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if let count = shot.markup?.pins.count, count > 0 {
                Text("\(count) pin\(count == 1 ? "" : "s")").font(.caption.bold()).monospacedDigit()
                    .foregroundStyle(FoveoTheme.cyan).padding(.horizontal, 9).frame(height: 23)
                    .background(FoveoTheme.canvas.opacity(0.94), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.leading, hovering || sending ? 42 : 10).padding(.top, 11).allowsHitTesting(false)
            }

            if let toast = shot.toast {
                ToastView(toast: toast)
            }
        }
        .environment(\.colorScheme, .dark)
        .onChange(of: sending) { store.sendPopoverOpen = sending }
        .onDisappear { if sending { store.sendPopoverOpen = false } }
        .frame(width: Layout.cardW, height: Layout.cardH)
        .clipShape(RoundedRectangle(cornerRadius: Layout.corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Layout.corner, style: .continuous)
                .strokeBorder(hovering || sending ? FoveoTheme.cyan : .white.opacity(0.2), lineWidth: 1.5)
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 5)
    }
}

/// The message in the middle of a card: a tick, or a warning.
private struct ToastView: View {
    let toast: Toast

    var body: some View {
        HStack(spacing: 8) {
            switch toast.kind {
            case .done: Image(systemName: "checkmark.circle.fill")
            case .failed: Image(systemName: "exclamationmark.circle.fill")
            }
            Text(toast.text)
        }
        .font(.system(size: 14, weight: .semibold))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.thickMaterial, in: Capsule())
        .shadow(radius: 8)
        .transition(.scale(scale: 0.8).combined(with: .opacity))
        .allowsHitTesting(false)
    }
}

private struct InfoChip: View {
    @ObservedObject var shot: Shot

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            HStack(spacing: 5) {
                if shot.isVideo { Image(systemName: "video.fill") }
                if shot.isVideo, let seconds = shot.duration {
                    Text(formatDuration(seconds))
                    Text("·").opacity(0.6)
                }
                if shot.kept { Image(systemName: "star.fill").foregroundStyle(.yellow) }
                if shot.hasMarkup { Image(systemName: "pencil.tip") }
                if let size = shot.pixelSize {
                    Text("\(Int(size.width)) × \(Int(size.height))")
                }
                Text("·").opacity(0.6)
                Text(ago(shot.created, now: context.date))
            }
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.black.opacity(0.55), in: Capsule())
        }
    }

    private func ago(_ date: Date, now: Date) -> String {
        let s = Int(now.timeIntervalSince(date))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86400 { return "\(s / 3600)h ago" }
        return "\(s / 86400)d ago"
    }
}

private struct CardControls: View {
    @ObservedObject var shot: Shot
    let store: ShotStore
    @Binding var sending: Bool

    var body: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.5), location: 0),
                    .init(color: .clear, location: 0.3),
                    .init(color: .clear, location: 0.6),
                    .init(color: .black.opacity(0.6), location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
            .allowsHitTesting(false)

            VStack {
                HStack {
                    RoundIcon(symbol: "xmark", help: "Dismiss. The file stays on disk") { store.dismissByHand(shot) }
                    Spacer()
                    MoveControls(store: store)
                    Spacer()
                    RoundIcon(symbol: "trash", help: "Move to Trash") { store.trash(shot) }
                }
                Spacer()
                HStack(spacing: 6) {
                    Button { Actions.copy(shot) } label: { Label("Copy", systemImage: "doc.on.doc") }
                        .help("Copy and dismiss. Hold ⌥ to keep it on the stack")
                    if shot.isStill {
                        Button { Actions.edit(shot) } label: { Label("Annotate", systemImage: "pencil.tip") }
                            .help("Open the markup editor")
                    }
                    Spacer(minLength: 0)
                    if shot.isStill {
                        SendToAI(shots: [shot], placement: .card, showing: $sending)
                    }
                }.buttonStyle(StudioButton(small: true, floating: true))
            }
            .padding(10)
        }
    }
}
