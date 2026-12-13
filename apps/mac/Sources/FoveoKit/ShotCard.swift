import AppKit
import SwiftUI

/// Keep the actions visible without covering the capture.
struct ShotCard: View {
    @ObservedObject var shot: Shot
    let store: ShotStore
    @State private var hovering: Bool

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
                    .padding(5).padding(.bottom, 42)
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
                HStack(spacing: 8) {
                    if shot.isStill {
                        Button { EditorWindowController.open(shot, pin: true) } label: {
                            Label("Pin for AI", systemImage: "pin.fill")
                        }.buttonStyle(StudioButton(primary: true, small: true))
                    }
                    Button { Actions.copy(shot) } label: { Label("Copy", systemImage: "doc.on.doc") }
                        .help("Copy and dismiss. Hold ⌥ to keep it on the stack")
                    if shot.isStill {
                        Button { Actions.edit(shot) } label: { Label("Annotate", systemImage: "pencil.tip") }
                    } else {
                        Button("Open") { Actions.edit(shot) }
                    }
                }.buttonStyle(StudioButton(small: true))
            }.padding(10)

            if hovering, let count = shot.markup?.pins.count, count > 0 {
                Text("\(count) pin\(count == 1 ? "" : "s")").font(.caption.bold()).monospacedDigit()
                    .foregroundStyle(FoveoTheme.cyan).padding(.horizontal, 9).frame(height: 23)
                    .background(FoveoTheme.canvas.opacity(0.94), in: Capsule())
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.leading, 42).padding(.top, 11).allowsHitTesting(false)
            }

            if let toast = shot.toast {
                ToastView(toast: toast)
            }
        }
        .environment(\.colorScheme, .dark)
        .frame(width: Layout.cardW, height: Layout.cardH)
        .clipShape(RoundedRectangle(cornerRadius: Layout.corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Layout.corner, style: .continuous)
                .strokeBorder(hovering ? FoveoTheme.cyan : .white.opacity(0.2), lineWidth: 1.5)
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
