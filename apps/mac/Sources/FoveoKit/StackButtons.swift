import AppKit
import SwiftUI

/// Drag the grip to move the whole stack out of the way. The corner button puts it back.
struct MoveControls: View {
    @ObservedObject var store: ShotStore
    @State private var gripHover = false

    var body: some View {
        HStack(spacing: 6) {
            RoundGlyph(symbol: "arrow.up.and.down.and.arrow.left.and.right", highlighted: gripHover)
                .overlay(MoveGrip(store: store) { gripHover = $0 })
            if store.customOrigin != nil {
                RoundIcon(symbol: "arrow.down.left", help: "Put the stack back in the corner") {
                    store.customOrigin = nil
                }
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.15), value: store.customOrigin != nil)
    }
}

/// A small dark circle with a symbol in it, as used along the top of a card.
struct RoundGlyph: View {
    let symbol: String
    var highlighted = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 11, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(Circle().fill(FoveoTheme.canvas.opacity(highlighted ? 1 : 0.76)))
            .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
    }
}

/// A `RoundGlyph` you can click. It darkens while you point at it.
struct RoundIcon: View {
    let symbol: String
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            RoundGlyph(symbol: symbol, highlighted: hover)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help).accessibilityLabel(help)
    }
}
