import AppKit
import SwiftUI

/// Window, sidebar, grouped-row and fill tones for the Mac windows, taken from the Mac app design.
/// Mac-only on purpose: the web and Chrome surfaces never draw native window chrome.
enum MacChrome {
    private static func tone(_ light: NSColor, _ dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    private static func hex(_ value: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                blue: CGFloat(value & 255) / 255, alpha: alpha)
    }

    private static func ink(_ alpha: CGFloat) -> NSColor { hex(0x141416, alpha) }
    private static func white(_ alpha: CGFloat) -> NSColor { NSColor(white: 1, alpha: alpha) }

    /// The main window surface.
    static let windowNS = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? hex(0x19191C) : hex(0xFFFFFF) }
    static let window = Color(nsColor: windowNS)
    /// Sidebars, the Notes column and the Settings header.
    static let sidebar = tone(hex(0xF4F3F0), hex(0x141417))
    /// The editor canvas behind the screenshot.
    static let canvas = tone(hex(0xECEBE7), hex(0x101012))
    static let canvasNS = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? hex(0x101012) : hex(0xECEBE7) }
    static let canvasDotNS = NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? white(0.10) : ink(0.09)
    }
    /// Cards that sit up off the surface: the Capture & Pin card, note cards, raised buttons.
    static let raised = tone(hex(0xFFFFFF), white(0.075))
    /// Settings groups.
    static let group = tone(hex(0xF9F8F6), white(0.035))
    static let fill = tone(ink(0.04), white(0.045))
    static let fill2 = tone(ink(0.065), white(0.075))
    static let fill3 = tone(ink(0.13), white(0.16))
    /// The selected sidebar item, list row or tab.
    static let selection = tone(ink(0.075), white(0.085))
    static let line = tone(ink(0.09), white(0.10))
    static let line2 = tone(ink(0.15), white(0.16))
    /// Quiet labels: section headers, counts, placeholders.
    static let faint = tone(ink(0.36), white(0.34))
    static let kbd = tone(ink(0.055), white(0.07))
    /// The menu bar popover's frosted tint, laid over the popover material.
    static let glass = tone(hex(0xFBFAF8, 0.74), hex(0x222226, 0.8))
    /// Coral as text on the surface: a touch darker in light, lighter in dark.
    static let coralText = tone(hex(0xC4402B), hex(0xF07560))
    static let coralTint = Color(nsColor: hex(0xE0523C, 0.12))
    static let coralTint2 = Color(nsColor: hex(0xE0523C, 0.2))
    static let coralGradient = LinearGradient(colors: [Color(nsColor: hex(0xEA634C)), Color(nsColor: hex(0xD9472F))],
                                              startPoint: .top, endPoint: .bottom)
    /// The menu bar's hero Capture & Pin card: the same coral, lit from the top left.
    static let coralCardGradient = LinearGradient(colors: [Color(nsColor: hex(0xEC6A52)), Color(nsColor: hex(0xD6452D))],
                                                  startPoint: .topLeading, endPoint: .bottomTrailing)
    /// The dark edge round coral controls, so they sit crisply on any surface.
    static let coralEdge = Color(nsColor: hex(0x8C2814, 0.7))
    static let mono = Font.system(size: 11, weight: .medium, design: .monospaced)
    /// The 1px light catching the top edge of raised cards and buttons.
    static let specular = tone(white(0.95), white(0.075))
    /// The warm coral glow in the corner of the Captures canvas.
    static let vignette = tone(hex(0xE0523C, 0.075), hex(0xE0523C, 0.085))
    /// The header wash over the canvas: the window tone fading out.
    static let headerWash = tone(white(1), hex(0x19191C, 0.7))
    /// Frosted bars laid over screenshots: the card quick actions and the Inbox callout.
    static let overlayGlass = tone(hex(0xFBFAF8, 0.9), hex(0x1E1E22, 0.88))
    /// Raised cards' soft drop shadow, warm in light and deep in dark.
    static let cardShadow = tone(hex(0x462D19, 0.22), NSColor(white: 0, alpha: 0.55))
    /// Dots on the Inbox preview's ground.
    static let dot = tone(ink(0.10), white(0.075))
    /// Starred captures: a warm amber, kept apart from coral (action) and emerald (resolved).
    static let star = Color(nsColor: hex(0xE9A23B))
}

extension View {
    /// A card raised off its surface: the raised fill, a hairline edge, light on the top edge and a soft shadow.
    func raisedCard(radius: CGFloat = 12, fill: Color = MacChrome.raised, lifted: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        // The shadow sits on the card's shape alone: shadowing the content would blur every glyph and cost far more to draw.
        return background(shape.fill(fill).shadow(color: MacChrome.cardShadow, radius: lifted ? 14 : 7, y: lifted ? 9 : 4))
            .overlay(shape.strokeBorder(lifted ? MacChrome.line2 : MacChrome.line, lineWidth: 0.5))
            .overlay(alignment: .top) {
                MacChrome.specular.frame(height: 1).padding(.horizontal, radius * 0.75).allowsHitTesting(false)
            }
    }
}

/// The canvas behind Captures: a calm surface with a warm coral glow in the top right and a soft lift bottom left.
struct CanvasBackdrop: View {
    var body: some View {
        ZStack {
            MacChrome.canvas
            GeometryReader { geometry in
                let size = geometry.size
                EllipticalGradient(colors: [MacChrome.vignette, .clear], center: UnitPoint(x: 0.88, y: -0.08),
                                   startRadiusFraction: 0, endRadiusFraction: 0.62)
                    .frame(width: size.width, height: size.height)
                EllipticalGradient(colors: [MacChrome.fill, .clear], center: UnitPoint(x: 0, y: 1.05),
                                   startRadiusFraction: 0, endRadiusFraction: 0.7)
                    .frame(width: size.width, height: size.height)
            }
        }
        .allowsHitTesting(false)
    }
}

/// A batch's status as a soft pill: coral while an agent reads, neutral while open, emerald once resolved.
struct StatusPill: View {
    let status: BatchSummary.Status
    /// "Reading · Claude Code" in the detail; just "Reading" in a narrow row.
    var agent: String? = nil

    static func title(_ status: BatchSummary.Status, agent: String? = nil) -> String {
        switch status {
        case .queued: "Open"
        case .read: agent.map { "Reading · \($0)" } ?? "Reading"
        case .resolved: "Resolved"
        }
    }

    var body: some View {
        let (fill, ink): (Color, Color) = switch status {
        case .queued: (MacChrome.fill2, FoveoTheme.secondary)
        case .read: (FoveoTheme.accentSoft, MacChrome.coralText)
        case .resolved: (FoveoTheme.readySoft, FoveoTheme.ready)
        }
        HStack(spacing: 5) {
            if status == .read { BlinkDot(color: ink, size: 5) }
            Text(Self.title(status, agent: agent)).lineLimit(1)
        }
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(ink)
        .padding(.horizontal, 7).frame(height: 18)
        .background(fill, in: Capsule())
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// A small dot that breathes while something is live (an agent reading).
struct BlinkDot: View {
    var color: Color = FoveoTheme.accent
    var size: CGFloat = 5
    var live = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .opacity(live && dim ? 0.35 : 1)
            .onAppear {
                guard live, !reduceMotion, !Outside.isInert else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { dim = true }
            }
            .accessibilityHidden(true)
    }
}

/// A shortcut written on a coral surface: plain white type, no cap.
struct CoralKeys: View {
    let keys: String
    var boxed = false

    var body: some View {
        Text(keys).font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, boxed ? 5 : 0).frame(height: 18)
            .background(boxed ? Color.white.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(boxed ? .white.opacity(0.2) : .clear, lineWidth: 0.5))
            .fixedSize()
    }
}

/// The tactile coral button: a lit gradient, a dark hairline edge and a warm glow under it.
struct CoralButton: ButtonStyle {
    var radius: CGFloat = 9
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        configuration.label
            .foregroundStyle(.white)
            .background(shape.fill(MacChrome.coralGradient).shadow(color: FoveoTheme.accent.opacity(0.45), radius: 6, y: 4))
            .overlay(alignment: .top) { Color.white.opacity(0.3).frame(height: 1).padding(.horizontal, radius * 0.6) }
            .overlay(shape.strokeBorder(MacChrome.coralEdge, lineWidth: 0.5))
            .brightness(configuration.isPressed ? -0.05 : hover ? 0.04 : 0)
            .contentShape(shape)
            .offset(y: configuration.isPressed ? 0.5 : 0)
            .onHover { hover = $0 }
            .animation(.easeOut(duration: FoveoThemeTokens.Motion.hoverMs / 1000), value: hover)
    }
}

/// A raised, tactile secondary button: raised fill, light on its top edge, a small shadow.
struct RaisedButton: ButtonStyle {
    var radius: CGFloat = 9
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        configuration.label
            .background(shape.fill(hover && enabled ? MacChrome.fill3 : MacChrome.raised).shadow(color: .black.opacity(0.12), radius: 1, y: 1))
            .overlay(alignment: .top) { MacChrome.specular.frame(height: 1).padding(.horizontal, radius * 0.6) }
            .overlay(shape.strokeBorder(MacChrome.line2, lineWidth: 0.5))
            .overlay(shape.fill(Color.black.opacity(configuration.isPressed ? 0.08 : 0)).allowsHitTesting(false))
            .contentShape(shape)
            .opacity(enabled ? 1 : 0.45)
            .onHover { hover = $0 }
            .animation(.easeOut(duration: FoveoThemeTokens.Motion.hoverMs / 1000), value: hover)
    }
}

/// The coral switch used across Settings and Welcome: a 32×19 track, white knob.
struct CoralSwitch: ToggleStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        // Just the switch: rows put their own title beside it, and callers give the accessibility label.
        HStack(spacing: 0) {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule().fill(configuration.isOn ? FoveoTheme.accent : MacChrome.fill3)
                Circle().fill(.white)
                    .shadow(color: .black.opacity(0.25), radius: 1.5, y: 1)
                    .overlay(Circle().strokeBorder(.black.opacity(0.08), lineWidth: 0.5))
                    .padding(2)
            }
            .frame(width: 32, height: 19)
            .contentShape(Capsule())
            .onTapGesture { configuration.isOn.toggle() }
            .animation(.spring(response: 0.25, dampingFraction: 0.75), value: configuration.isOn)
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(configuration.isOn ? "On" : "Off")
            .accessibilityAction { configuration.isOn.toggle() }
        }
        .opacity(enabled ? 1 : 0.45)
    }
}

extension ToggleStyle where Self == CoralSwitch {
    static var coral: CoralSwitch { CoralSwitch() }
}

/// The search box in the Foveo window's top bar.
struct ChromeSearchField: View {
    let prompt: String
    @Binding var text: String
    /// Nil fills the width it's given.
    var width: CGFloat? = 200
    /// Takes the keyboard each time this changes (⌘F).
    var focusRequest = 0
    /// The shortcut that focuses it, shown while it's empty and idle.
    var keycap: String? = nil
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(MacChrome.faint)
            TextField(prompt, text: $text).textFieldStyle(.plain).font(.system(size: 12.5)).focused($focused)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(MacChrome.faint)
                }
                .buttonStyle(.plain).accessibilityLabel("Clear search")
            } else if let keycap, !focused {
                Keycap(keycap)
            }
        }
        .padding(.leading, 9).padding(.trailing, 6).frame(width: width, height: 30)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .background(MacChrome.fill, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(focused ? FoveoTheme.accent : MacChrome.line, lineWidth: focused ? 1 : 0.5))
        .background(RoundedRectangle(cornerRadius: 8).fill(focused ? FoveoTheme.accentSoft : .clear).padding(-3))
        .onChange(of: focusRequest) { focused = true }
    }
}

/// A small ink dot with a slow ring, for a running Hub. Neutral on purpose: coral means action and
/// emerald means resolved.
struct LiveDot: View {
    var size: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Circle().fill(FoveoTheme.ink).frame(width: size, height: size)
            .background {
                Circle().strokeBorder(FoveoTheme.ink, lineWidth: 1.5)
                    .frame(width: size + 8, height: size + 8)
                    .scaleEffect(pulse ? 1.15 : 0.5).opacity(pulse ? 0 : 0.7)
            }
            .onAppear {
                guard !reduceMotion, !Outside.isInert else { return }
                withAnimation(.easeOut(duration: 2.4).repeatForever(autoreverses: false)) { pulse = true }
            }
            .accessibilityHidden(true)
    }
}

/// Lets an empty stretch of a full-height content view drag the window, like a title bar.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
        }
    }

    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// A quiet section label above a list or group: "Today", "Open", "Startup".
struct SectionLabel: View {
    let title: String
    var faint = false

    init(_ title: String, faint: Bool = false) {
        self.title = title
        self.faint = faint
    }

    var body: some View {
        Text(title).font(.system(size: faint ? 11 : 12, weight: .semibold))
            .foregroundStyle(faint ? MacChrome.faint : FoveoTheme.secondary)
            .lineLimit(1)
    }
}

/// Calm, human times: "Just now", "2 min ago", "1 hr ago", "Yesterday", "Sat", "14 Nov".
enum RelativeStamp {
    static func text(for date: Date, now: Date = Date(), calendar: Calendar = .current, suffix: Bool = true) -> String {
        let seconds = now.timeIntervalSince(date)
        let ago = suffix ? " ago" : ""
        if seconds < 60 { return "Just now" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min\(ago)" }
        if calendar.isDate(date, inSameDayAs: now) || seconds < 6 * 3600 {
            return "\(Int(seconds / 3600)) hr\(ago)"
        }
        if calendar.isDateInYesterday(date) || calendar.isDate(date, inSameDayAs: now.addingTimeInterval(-86_400)) {
            return "Yesterday"
        }
        if seconds < 6 * 86_400 { return date.formatted(.dateTime.weekday(.abbreviated)) }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// "3 pins · 2 min ago", or just the time when there are no pins.
    static func caption(pins: Int, date: Date, now: Date = Date(), suffix: Bool = true) -> String {
        let time = text(for: date, now: now, suffix: suffix)
        return pins > 0 ? "\(pins) pin\(pins == 1 ? "" : "s") · \(time)" : time
    }
}

/// Grouped Settings rows: a quiet label above a rounded group whose rows are split by hairlines.
struct SettingsGroup<Content: View>: View {
    let title: String?
    @ViewBuilder let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let title { SectionLabel(title).padding(.horizontal, 4) }
            _VariadicView.Tree(RowDivider()) { content }
                .background(MacChrome.group, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(MacChrome.line2, lineWidth: 0.5))
        }
    }

    private struct RowDivider: _VariadicView_MultiViewRoot {
        func body(children: _VariadicView.Children) -> some View {
            VStack(spacing: 0) {
                ForEach(children) { child in
                    if child.id != children.first?.id { Hairline() }
                    child
                }
            }
        }
    }
}

/// One Settings row: a title with an optional detail line on the left, a control on the right.
struct SettingsRow<Accessory: View>: View {
    let title: String
    var detail: String?
    var symbol: String?
    @ViewBuilder let accessory: Accessory

    init(_ title: String, detail: String? = nil, symbol: String? = nil, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 14) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(FoveoTheme.secondary).frame(width: 18)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .medium))
                if let detail {
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(FoveoTheme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(minHeight: 46)
    }
}

/// A Settings switch row.
struct SettingsToggle: View {
    let title: String
    var detail: String?
    var symbol: String?
    @Binding var isOn: Bool

    init(_ title: String, detail: String? = nil, symbol: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        _isOn = isOn
    }

    var body: some View {
        SettingsRow(title, detail: detail, symbol: symbol) {
            Toggle(title, isOn: $isOn).toggleStyle(.coral).accessibilityLabel(title)
        }
    }
}

/// An icon-only toolbar button: 28pt, quiet until hovered.
struct ChromeIconButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 28
    var tint: Color? = nil
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(tint ?? (hover ? FoveoTheme.ink : FoveoTheme.secondary))
                .frame(width: size, height: size)
                .background(hover && enabled ? MacChrome.fill2 : .clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).opacity(enabled ? 1 : 0.35)
        .onHover { hover = $0 }
        .help(help).accessibilityLabel(help)
    }
}
