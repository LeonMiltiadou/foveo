import SwiftUI

enum FoveoTheme {
    static let canvas = Color(nsColor: RGBA.slate.ns)
    static let panel = Color(red: 22/255, green: 30/255, blue: 46/255)
    static let card = Color(red: 30/255, green: 41/255, blue: 59/255)
    static let cyan = Color(nsColor: RGBA.sky.ns)
    static let line = Color.primary.opacity(0.11)
    static let ink = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? RGBA.sky.ns : NSColor(srgbRed: 0.01, green: 0.40, blue: 0.59, alpha: 1)
    })
}

struct FoveoMark: View {
    var size: CGFloat = 22

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.27).fill(FoveoTheme.canvas)
            ForEach([0.74, 0.46], id: \.self) { scale in
                Circle().stroke(FoveoTheme.cyan.opacity(scale > 0.5 ? 0.7 : 1), lineWidth: size * 0.056)
                    .frame(width: size * scale)
            }
            Circle().fill(.white).frame(width: size * 0.2)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

extension View {
    func studioCard(radius: CGFloat = 12, fill: Color = .primary.opacity(0.045)) -> some View {
        background(fill, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).strokeBorder(FoveoTheme.line).allowsHitTesting(false))
    }

    func studioChrome() -> some View {
        background(FoveoTheme.canvas).environment(\.colorScheme, .dark).tint(FoveoTheme.cyan)
    }
}

struct Keycap: View {
    let keys: String
    init(_ keys: String) { self.keys = keys }

    var body: some View {
        Text(keys).font(.system(size: 12, weight: .medium, design: .rounded)).monospacedDigit()
            .padding(.horizontal, 7).frame(height: 22).studioCard(radius: 6).fixedSize()
    }
}

struct StatusPill: View {
    let title: String
    var ready = true

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(ready ? Color.green : FoveoTheme.ink).frame(width: 7, height: 7)
            Text(title).font(.system(size: 12, weight: .medium)).monospacedDigit().lineLimit(1)
        }
        .padding(.horizontal, 10).frame(height: 26)
        .background(Color.primary.opacity(0.065), in: Capsule())
    }
}

struct StudioButton: ButtonStyle {
    var primary = false
    var small = false
    var floating = false
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        let primaryFill = enabled ? FoveoTheme.cyan : Color.gray.opacity(0.45)
        configuration.label
            .font(.system(size: small ? 12 : 13, weight: .semibold))
            .lineLimit(1).fixedSize()
            .padding(.horizontal, small ? 10 : 16).frame(height: small ? 28 : 35)
            .foregroundStyle(primary && enabled ? FoveoTheme.canvas : floating ? .white : Color.primary)
            .background(primary ? primaryFill : floating ? FoveoTheme.canvas.opacity(0.9) : Color.primary.opacity(0.085),
                        in: Capsule())
            .overlay(Capsule().strokeBorder(primary ? .clear : FoveoTheme.line))
            .contentShape(Capsule())
            .overlay(Capsule().fill(.white.opacity(hover && enabled ? 0.10 : 0)).allowsHitTesting(false))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : (primary ? 1 : 0.45))
            .onHover { hover = $0 }
    }
}

extension HotKeys.Key {
    var title: String {
        switch self {
        case .pin: summary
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
    @State private var hovered: HotKeys.Key?

    var body: some View {
        VStack(spacing: 8) {
            Button { capture(.pin) } label: {
                HStack(spacing: compact ? 5 : 8) {
                    Image(systemName: "viewfinder")
                    Text(compact ? "Capture & Pin" : HotKeys.Key.pin.title).fixedSize()
                    Spacer(minLength: 0)
                    Keycap(HotKeys.Key.pin.label)
                }
                .font(.system(size: compact ? 13 : 16, weight: .semibold))
                .padding(.horizontal, compact ? 10 : 16).frame(height: compact ? 42 : 48)
                .foregroundStyle(FoveoTheme.canvas)
                .background(FoveoTheme.cyan, in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }
            HStack(spacing: 7) {
                ForEach([HotKeys.Key.four, .eight, .nine], id: \.self) { key in
                    Button { capture(key) } label: {
                        let layout = compact ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 5))
                        layout {
                            Image(systemName: key.symbol)
                            Text(key.title).fontWeight(.medium)
                            if !compact { Text(key.label).foregroundStyle(.secondary) }
                        }.font(compact ? .caption : .callout).frame(maxWidth: .infinity).frame(height: compact ? 46 : 36)
                            .studioCard(radius: 9, fill: hovered == key ? FoveoTheme.cyan.opacity(0.19) : FoveoTheme.card)
                            .contentShape(Rectangle())
                    }.onHover { hovered = $0 ? key : nil }.help(key.summary + " " + key.label)
                }
            }
        }.buttonStyle(.plain)
    }
}
