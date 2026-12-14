import AppKit
import SwiftUI

/// Keep the actions visible without covering the capture.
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
            Rectangle().fill(FoveoTheme.card)
            FoveoTheme.panel.padding(.bottom, 46)
            Hairline().frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 46)

            if let image = shot.thumbnail {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .padding(6).padding(.bottom, 46)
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

            VStack {
                if hovering {
                    HStack {
                        RoundIcon(symbol: "xmark", help: "Dismiss. The file stays on disk") { store.dismissByHand(shot) }
                        Spacer()
                        MoveControls(store: store)
                        Spacer()
                        RoundIcon(symbol: "trash", help: "Move to Trash") { store.trash(shot) }
                    }.transition(.opacity)
                }
                Spacer()
                HStack(spacing: 4) {
                    if shot.isStill {
                        Button { EditorWindowController.open(shot, pin: true) } label: {
                            Label("Pin", systemImage: "pin")
                        }.help("Pin notes and annotate")
                    }
                    if shot.isVideo {
                        Button { Actions.edit(shot) } label: { Label("Review", systemImage: "film.stack") }
                            .help("Pick keyframes, pin moments and redact. Right-click for Open, Reveal and Copy File")
                    }
                    Button { Actions.copy(shot) } label: { Label("Copy", systemImage: "doc.on.doc") }
                        .help(shot.isVideo ? "Copy the recording file and dismiss" : "Copy and dismiss. Hold ⌥ to keep it on the stack")
                    if shot.isStill || shot.isVideo {
                        SendToAI(shots: [shot], placement: .card, showing: $sending, onSent: { shots, keep in
                            store.finish(shots, message: "Sent", keep: keep)
                        })
                        .onChange(of: sending) { store.sendPopoverOpen = sending }
                        .onDisappear { if sending { store.sendPopoverOpen = false } }
                    } else {
                        Button { Actions.edit(shot) } label: { Label("Open", systemImage: "play.rectangle") }
                            .help("Open in its default app")
                        Button { Actions.reveal(shot) } label: { Label("Reveal", systemImage: "folder") }
                            .help("Show in Finder")
                    }
                }.buttonStyle(QuietButton()).labelStyle(CardAction())
            }.padding(10)

            if hovering, let count = shot.markup?.pinCount, count > 0 {
                HStack(spacing: 5) {
                    Circle().fill(FoveoTheme.pin).frame(width: 6, height: 6)
                    Text("\(count) pin\(count == 1 ? "" : "s")")
                }
                .font(.caption.weight(.semibold)).monospacedDigit()
                .foregroundStyle(FoveoTheme.ink).padding(.horizontal, 9).frame(height: 26)
                .background(FoveoTheme.card.opacity(0.95), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(FoveoTheme.border, lineWidth: 1))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.leading, 42).padding(.top, 10).allowsHitTesting(false)
            }

            if let toast = shot.toast {
                ToastView(toast: toast)
            }
        }
        .foregroundStyle(FoveoTheme.ink)
        .frame(width: Layout.cardW, height: Layout.cardH)
        .clipShape(RoundedRectangle(cornerRadius: Layout.corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Layout.corner, style: .continuous)
                .strokeBorder(hovering ? FoveoTheme.border : FoveoTheme.line, lineWidth: 1)
        )
        .compositingGroup()
        .shadow(color: .black.opacity(0.2), radius: 10, y: 5)
    }
}

private struct CardAction: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon; configuration.title }
            .font(.system(size: 12, weight: .medium)).frame(maxWidth: .infinity).frame(height: 28)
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
