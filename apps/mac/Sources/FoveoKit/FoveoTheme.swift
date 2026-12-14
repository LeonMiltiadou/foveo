import SwiftUI

extension FoveoThemeTokens.Swatch {
    var ns: NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
}

/// AppKit owns the dynamic colours so drawing, native windows and SwiftUI stay in sync.
/// Every value comes from the generated `FoveoThemeTokens`, shared with the web and Chrome surfaces.
enum FoveoTheme {
    private typealias Light = FoveoThemeTokens.Light
    private typealias Dark = FoveoThemeTokens.Dark
    private typealias Brand = FoveoThemeTokens.Brand

    private static func adaptive(_ light: FoveoThemeTokens.Swatch, _ dark: FoveoThemeTokens.Swatch) -> NSColor {
        NSColor(name: nil) { appearance in
            (appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light).ns
        }
    }

    // AppKit colours, for drawing code and native windows.
    static let background = adaptive(Light.bg, Dark.bg)
    static let surface = adaptive(Light.surface, Dark.surface)
    static let subtle = adaptive(Light.subtle, Dark.subtle)
    static let text = adaptive(Light.ink, Dark.ink)
    static let inverse = adaptive(Light.onInk, Dark.onInk)
    static let edge = adaptive(Light.borderStrong, Dark.borderStrong)
    static let glass = adaptive(Light.glass, Dark.glass)
    /// The single brand accent: selection rings, focus, the pin.
    static let focus = Brand.coral.ns
    static let coralColor = Brand.coral.ns
    static let emeraldColor = Brand.emerald.ns

    // SwiftUI colours.
    static let canvas = Color(nsColor: background)
    static let panel = Color(nsColor: subtle)
    static let card = Color(nsColor: surface)
    static let inset = Color(nsColor: adaptive(Light.hover, Dark.hover))
    static let line = Color(nsColor: adaptive(Light.border, Dark.border))
    static let border = Color(nsColor: edge)
    static let ink = Color(nsColor: text)
    static let onInk = Color(nsColor: inverse)
    static let secondary = Color(nsColor: adaptive(Light.secondary, Dark.secondary))
    static let tertiary = Color(nsColor: adaptive(Light.tertiary, Dark.tertiary))
    static let accent = Color(nsColor: Brand.coral.ns)
    static let accentHover = Color(nsColor: Brand.coralHover.ns)
    static let accentSoft = Color(nsColor: Brand.coralSoft.ns)
    static let onAccent = Color(nsColor: Brand.onAccent.ns)
    static let pin = Color(nsColor: Brand.coral.ns)
    /// Emerald is only ever used for Resolved / Done.
    static let ready = Color(nsColor: Brand.emerald.ns)
    static let readySoft = Color(nsColor: Brand.emeraldSoft.ns)
    static let danger = Color(nsColor: Brand.danger.ns)
    static let queued = tertiary
    static let reading = accent
    static let title = Font.system(size: 22, weight: .semibold)
}

/// The Foveo mark: a viewfinder of four corner brackets around a coral pin.
struct FoveoMark: View {
    var size: CGFloat = 22
    /// Draw on an ink tile, like the app icon. Plain marks sit directly on the surface.
    var tile = true

    var body: some View {
        ZStack {
            if tile {
                RoundedRectangle(cornerRadius: size * 0.226).fill(FoveoTheme.ink)
            }
            let inner = tile ? size * 0.594 : size
            ViewfinderCorners()
                .stroke(tile ? FoveoTheme.onInk : FoveoTheme.ink,
                        style: StrokeStyle(lineWidth: inner * 4.5 / 64, lineCap: .round, lineJoin: .round))
                .frame(width: inner, height: inner)
            Circle().fill(.white).frame(width: inner * 26 / 64)
            Circle().fill(FoveoTheme.pin).frame(width: inner * 21 / 64)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    /// A crisp template image for the menu bar: corner brackets around a solid pin.
    static func menuBarTemplate(size: CGFloat = 18) -> NSImage {
        let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { rect in
            let unit = rect.width / 64
            let corners = NSBezierPath(cgPath: ViewfinderCorners.path(in: rect.insetBy(dx: unit * 2, dy: unit * 2)))
            corners.lineWidth = max(1.5, unit * 5.5)
            corners.lineCapStyle = .round
            corners.lineJoinStyle = .round
            NSColor.black.setStroke()
            corners.stroke()
            NSColor.black.setFill()
            let dot = unit * 13
            NSBezierPath(ovalIn: CGRect(x: rect.midX - dot, y: rect.midY - dot, width: dot * 2, height: dot * 2)).fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Foveo"
        return image
    }
}

/// The four rounded corner brackets of the mark, drawn in a 64-unit box.
struct ViewfinderCorners: Shape {
    func path(in rect: CGRect) -> Path { Path(Self.path(in: rect)) }

    static func path(in rect: CGRect) -> CGPath {
        let s = rect.width / 64
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        let path = CGMutablePath()
        // Top left, top right, bottom right, bottom left.
        path.move(to: p(6, 21)); path.addLine(to: p(6, 13)); path.addQuadCurve(to: p(13, 6), control: p(6, 6)); path.addLine(to: p(21, 6))
        path.move(to: p(43, 6)); path.addLine(to: p(51, 6)); path.addQuadCurve(to: p(58, 13), control: p(58, 6)); path.addLine(to: p(58, 21))
        path.move(to: p(58, 43)); path.addLine(to: p(58, 51)); path.addQuadCurve(to: p(51, 58), control: p(58, 58)); path.addLine(to: p(43, 58))
        path.move(to: p(21, 58)); path.addLine(to: p(13, 58)); path.addQuadCurve(to: p(6, 51), control: p(6, 58)); path.addLine(to: p(6, 43))
        return path
    }
}

/// The one pin spec shared by the canvas, the notes sidebar and the Inbox: a 24pt coral disc with a
/// 2pt white ring, a faint dark hairline outside it, a soft shadow and tabular numerals. Resolved
/// pins turn emerald with a check.
struct PinBadge: View {
    let number: Int
    var size: CGFloat = FoveoThemeTokens.Pin.size
    var resolved = false

    var body: some View {
        let ring = size * FoveoThemeTokens.Pin.ringWidth / FoveoThemeTokens.Pin.size
        ZStack {
            Circle().fill(Color(nsColor: FoveoThemeTokens.Pin.ring.ns))
            Circle().fill(resolved ? FoveoTheme.ready : FoveoTheme.pin).padding(ring)
            if resolved {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundStyle(.white)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Text("\(number)")
                    .font(.system(size: size * 0.46, weight: .semibold).monospacedDigit())
                    .lineLimit(1).minimumScaleFactor(0.5).foregroundStyle(.white).padding(ring + 1)
            }
        }
        .frame(width: size, height: size)
        .overlay(Circle().strokeBorder(Color(nsColor: FoveoThemeTokens.Pin.hairline.ns), lineWidth: 0.5)
            .padding(-0.5))
        .shadow(color: .black.opacity(0.16), radius: size * 0.08, y: size * 0.04)
        .animation(.easeOut(duration: FoveoThemeTokens.Motion.resolveMs / 1000), value: resolved)
        .accessibilityLabel(resolved ? "Pin \(number), resolved" : "Pin \(number)")
    }
}

/// The unified Inbox status mark: hollow grey for queued, half coral while an agent reads,
/// an emerald check once resolved.
struct StatusDot: View {
    let status: BatchSummary.Status
    var size: CGFloat = 10

    var body: some View {
        ZStack {
            switch status {
            case .queued:
                Circle().strokeBorder(FoveoTheme.tertiary, lineWidth: 1.5)
            case .read:
                Circle().strokeBorder(FoveoTheme.accent, lineWidth: 1.5)
                HalfDisc().fill(FoveoTheme.accent).padding(size * 0.2)
            case .resolved:
                Circle().fill(FoveoTheme.ready)
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.55, weight: .heavy))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(status.title)
    }
}

/// The left half of a circle, for the "reading" status.
private struct HalfDisc: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addArc(center: CGPoint(x: rect.midX, y: rect.midY), radius: rect.width / 2,
                    startAngle: .degrees(-90), endAngle: .degrees(90), clockwise: true)
        path.closeSubpath()
        return path
    }
}

/// A modern count badge: a small rounded pill, never "(3)".
struct CountPill: View {
    let count: Int
    var prominent = false

    var body: some View {
        Text("\(count)")
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(prominent ? FoveoTheme.onAccent : FoveoTheme.secondary)
            .padding(.horizontal, 6).frame(minWidth: 20).frame(height: 18)
            .background(prominent ? FoveoTheme.accent : FoveoTheme.inset, in: Capsule())
            .fixedSize()
            .accessibilityLabel("\(count)")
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
        let color = inverted ? Color.white : FoveoTheme.secondary
        Text(keys).font(.system(size: 11, weight: .medium, design: .rounded)).monospacedDigit()
            .foregroundStyle(color.opacity(inverted ? 0.92 : 1)).padding(.horizontal, 5).frame(height: 18)
            .background(color.opacity(inverted ? 0.18 : 0.08), in: RoundedRectangle(cornerRadius: 5))
            .fixedSize()
    }
}

struct StatusLabel: View {
    let title: String
    var color = FoveoTheme.accent

    var body: some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(title).font(.callout).monospacedDigit().lineLimit(1).foregroundStyle(FoveoTheme.secondary)
        }.help(title)
    }
}

extension BatchSummary.Status {
    var title: String {
        switch self {
        case .queued: "Queued"
        case .read: "Reading"
        case .resolved: "Resolved"
        }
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
        let fill = primary ? (hover && enabled ? FoveoTheme.accentHover : FoveoTheme.accent) : FoveoTheme.card
        configuration.label
            .font(.system(size: small ? 12 : 13, weight: primary ? .semibold : .medium))
            .lineLimit(1).fixedSize(horizontal: !wide, vertical: true)
            .padding(.horizontal, small ? 10 : 14)
            .frame(maxWidth: wide ? .infinity : nil).frame(height: wide ? 40 : small ? 28 : 35)
            .foregroundStyle(primary ? FoveoTheme.onAccent : FoveoTheme.ink)
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(primary ? .clear : floating ? FoveoTheme.border : FoveoTheme.line))
            .compositingGroup()
            .shadow(color: .black.opacity(floating ? 0.14 : 0.05), radius: floating ? 3 : 1, y: 1)
            .overlay(shape.fill((primary ? Color.black : FoveoTheme.ink)
                .opacity(configuration.isPressed ? 0.12 : !primary && hover && enabled ? 0.05 : 0)).allowsHitTesting(false))
            .contentShape(shape)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(enabled ? 1 : 0.45)
            .animation(.easeOut(duration: FoveoThemeTokens.Motion.hoverMs / 1000), value: hover)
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

/// The menu bar's capture controls: one confident Capture & Pin tile, then a quiet row of
/// Area, Window and Open Foveo whose shortcuts appear on hover.
struct CaptureTiles: View {
    let capture: (HotKeys.Key) -> Void
    var openFoveo: () -> Void = {}

    var body: some View {
        VStack(spacing: 8) {
            Button { capture(.pin) } label: {
                HStack(spacing: 11) {
                    PinBadge(number: 1, size: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(HotKeys.Key.pin.title).font(.system(size: 14, weight: .semibold))
                        Text("Select, pin, send to your agent").font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                    Spacer(minLength: 0)
                    Keycap(HotKeys.Key.pin.label, inverted: true)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12).frame(height: 54)
                .background(LinearGradient(colors: [FoveoTheme.accent, FoveoTheme.accentHover],
                                           startPoint: .top, endPoint: .bottom),
                            in: RoundedRectangle(cornerRadius: FoveoThemeTokens.Radius.md))
                .contentShape(RoundedRectangle(cornerRadius: FoveoThemeTokens.Radius.md))
            }
            .buttonStyle(PressScale())
            .help("Capture & Pin \(HotKeys.Key.pin.label)")
            .accessibilityLabel("Capture & Pin")

            HStack(spacing: 6) {
                SecondaryTile(title: HotKeys.Key.four.title, symbol: "viewfinder",
                              shortcut: HotKeys.Key.four.label) { capture(.four) }
                SecondaryTile(title: HotKeys.Key.eight.title, symbol: "macwindow",
                              shortcut: HotKeys.Key.eight.label) { capture(.eight) }
                SecondaryTile(title: "Open Foveo", symbol: "square.grid.2x2", shortcut: "⌘L", action: openFoveo)
            }
        }
    }
}

private struct PressScale: ButtonStyle {
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .brightness(hover ? 0.03 : 0)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hover = $0 }
    }
}

private struct SecondaryTile: View {
    let title: String
    let symbol: String
    let shortcut: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 15, weight: .regular)).frame(height: 18)
                ZStack {
                    Text(title).opacity(hover ? 0 : 1)
                    Text(shortcut).monospacedDigit().foregroundStyle(FoveoTheme.secondary).opacity(hover ? 1 : 0)
                }
                .font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            }
            .frame(maxWidth: .infinity).frame(height: 52)
            .background(hover ? FoveoTheme.inset : FoveoTheme.panel, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
            .animation(.easeOut(duration: FoveoThemeTokens.Motion.hoverMs / 1000), value: hover)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("\(title) \(shortcut)")
        .accessibilityLabel(title)
    }
}
