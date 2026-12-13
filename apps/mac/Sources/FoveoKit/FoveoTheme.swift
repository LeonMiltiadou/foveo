import SwiftUI

/// AppKit owns the dynamic colours so drawing, native windows and SwiftUI stay in sync.
enum FoveoTheme {
    private static func rgb(_ hex: Int, alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }

    private static func adaptive(_ light: Int, _ dark: Int, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            rgb(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light, alpha: alpha)
        }
    }

    static let background = adaptive(0xFBFBFD, 0x161618)
    static let surface = adaptive(0xFFFFFF, 0x222226)
    static let text = adaptive(0x1D1D1F, 0xF5F5F7)
    static let inverse = adaptive(0xFFFFFF, 0x141416)
    static let focus = adaptive(0x2563EB, 0x5B9BFF)
    static let edge = adaptive(0, 0xFFFFFF, alpha: 0.14)

    static let canvas = Color(nsColor: background)
    static let panel = Color(nsColor: adaptive(0xF3F3F5, 0x1C1C1F))
    static let card = Color(nsColor: surface)
    static let inset = Color(nsColor: adaptive(0xEBEBEF, 0x2A2A2F))
    static let line = Color(nsColor: adaptive(0, 0xFFFFFF, alpha: 0.08))
    static let border = Color(nsColor: edge)
    static let ink = Color(nsColor: text)
    static let onInk = Color(nsColor: inverse)
    static let secondary = Color(nsColor: adaptive(0x636366, 0xA1A1A6))
    static let tertiary = Color(nsColor: adaptive(0x8E8E93, 0x6E6E73))
    static let accent = Color(nsColor: focus)
    static let pin = Color(nsColor: RGBA.coral.ns)
    static let ready = Color(nsColor: rgb(0x2FA85A))
    static let queued = Color(nsColor: rgb(0xD9822B))
    static let reading = Color(nsColor: rgb(0x3B82F6))
    static let title = Font.system(size: 22, weight: .semibold)
}

struct FoveoMark: View {
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26).fill(FoveoTheme.ink)
            ForEach([0.72, 0.44], id: \.self) { scale in
                Circle().stroke(FoveoTheme.onInk, lineWidth: size * 0.061).frame(width: size * scale)
            }
            Circle().fill(FoveoTheme.pin).frame(width: size * 0.2)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension View {
    func studioCard(radius: CGFloat = 12, fill: Color = FoveoTheme.card) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(FoveoTheme.line).allowsHitTesting(false))
    }

    func studioChrome(_ fill: Color = FoveoTheme.canvas) -> some View {
        background(fill).foregroundStyle(FoveoTheme.ink, FoveoTheme.secondary, FoveoTheme.tertiary)
            .tint(FoveoTheme.accent)
    }
}

struct Hairline: View {
    var vertical = false
    @Environment(\.displayScale) private var scale

    var body: some View {
        FoveoTheme.line.frame(width: vertical ? 1 / scale : nil, height: vertical ? nil : 1 / scale)
    }
}

struct Keycap: View {
    let keys: String
    var inverted: Bool
    init(_ keys: String, inverted: Bool = false) { self.keys = keys; self.inverted = inverted }

    var body: some View {
        let color = inverted ? FoveoTheme.onInk : FoveoTheme.secondary
        Text(keys).font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(color).padding(.horizontal, 5).frame(height: 19)
            .background(color.opacity(inverted ? 0.12 : 0.07), in: RoundedRectangle(cornerRadius: 5))
            .fixedSize()
    }
}

struct StatusLabel: View {
    let title: String
    var color = FoveoTheme.ready

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.callout).monospacedDigit().lineLimit(1).foregroundStyle(FoveoTheme.secondary)
        }.help(title)
    }
}

extension BatchSummary {
    var statusColor: Color {
        switch status {
        case .queued: FoveoTheme.queued
        case .read: FoveoTheme.reading
        case .resolved: FoveoTheme.ready
        }
    }
}

struct StudioButton: ButtonStyle {
    var primary = false
    var small = false
    var floating = false
    var wide = false
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        configuration.label
            .font(.system(size: small ? 12 : 13, weight: primary ? .semibold : .medium))
            .lineLimit(1).fixedSize(horizontal: !wide, vertical: true)
            .padding(.horizontal, small ? 10 : 14)
            .frame(maxWidth: wide ? .infinity : nil).frame(height: wide ? 40 : small ? 28 : 35)
            .foregroundStyle(primary ? FoveoTheme.onInk : FoveoTheme.ink)
            .background(primary ? FoveoTheme.ink : FoveoTheme.card, in: shape)
            .overlay(shape.strokeBorder(primary ? .clear : floating ? FoveoTheme.border : FoveoTheme.line))
            .compositingGroup()
            .shadow(color: .black.opacity(floating ? 0.14 : 0.05), radius: floating ? 3 : 1, y: 1)
            .overlay(shape.fill((primary ? FoveoTheme.onInk : FoveoTheme.ink)
                .opacity(configuration.isPressed ? 0.16 : hover && enabled ? 0.07 : 0)).allowsHitTesting(false))
            .contentShape(shape)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(enabled ? 1 : 0.45)
            .onHover { hover = $0 }
    }
}

/// A full hit target with no permanent outline for navigation and toolbar controls.
struct QuietButton: ButtonStyle {
    var selected = false
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(selected || configuration.isPressed ? FoveoTheme.inset :
                            hover && enabled ? FoveoTheme.ink.opacity(0.055) : .clear,
                        in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
            .onHover { hover = $0 }
    }
}

extension HotKeys.Key {
    var title: String {
        switch self {
        case .pin: "Capture & Pin"
        case .four: "Area"
        case .eight: "Window"
        case .nine: "Screen"
        }
    }

    var symbol: String {
        switch self {
        case .pin: "pin.fill"
        case .four: "viewfinder"
        case .eight: "macwindow"
        case .nine: "display"
        }
    }
}

struct CaptureTiles: View {
    var compact = false
    let capture: (HotKeys.Key) -> Void

    var body: some View {
        VStack(spacing: 8) {
            Button { capture(.pin) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "viewfinder").font(.system(size: 15, weight: .medium))
                    Text(compact ? "Capture" : HotKeys.Key.pin.title)
                    Spacer(minLength: 0)
                    Keycap(HotKeys.Key.pin.label, inverted: true)
                }
            }.buttonStyle(StudioButton(primary: true, wide: true)).help("Capture & Pin ⇧⌘A")
            HStack(spacing: compact ? 4 : 6) {
                ForEach([HotKeys.Key.four, .eight, .nine], id: \.self) { key in
                    Button { capture(key) } label: {
                        let layout = compact ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 5))
                        layout {
                            Image(systemName: key.symbol).font(.system(size: compact ? 14 : 12)).frame(height: 16)
                            Text(key.title).font(compact ? .caption : .callout.weight(.medium)).lineLimit(1)
                            if !compact { Keycap(key.label) }
                        }
                        .frame(maxWidth: .infinity).frame(height: compact ? 46 : 32)
                        .background(compact ? .clear : FoveoTheme.panel, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(compact ? .clear : FoveoTheme.line))
                    }.buttonStyle(QuietButton()).help(key.summary + " " + key.label)
                }
            }
        }
    }
}
