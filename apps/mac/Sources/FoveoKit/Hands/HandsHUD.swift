import AppKit
import SwiftUI

/// What the pill's buttons do. Set by `HandsService`; the HUD itself decides nothing.
struct HandsPillActions {
    var pause: () -> Void = {}
    var takeOver: () -> Void = {}
    var resume: () -> Void = {}
    var stop: () -> Void = {}
    var answer: (String) -> Void = { _ in }
    var back: (String) -> Void = { _ in }
}

/// The calm top pill: what Hands is doing, and the person's controls. Warm neutrals with the coral accent
/// while Foveo acts, plain ink once the person has control, a still soft dot while it waits for the next plan.
struct HandsPillView: View {
    let state: HandsHUDState
    var actions = HandsPillActions()

    var body: some View {
        HStack(spacing: 12) {
            indicator
            VStack(alignment: .leading, spacing: 2) {
                Text(state.intent.isEmpty ? "Foveo Hands" : state.intent)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(FoveoTheme.ink)
                    .lineLimit(1)
                Text(state.step)
                    .font(.system(size: 12))
                    .foregroundStyle(FoveoTheme.secondary)
                    .lineLimit(1)
                if let note = state.note {
                    Text(note)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(FoveoTheme.accent)
                        .lineLimit(1)
                }
                if let headsUp = state.headsUp, state.mode == .asking {
                    Label(headsUp, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(FoveoTheme.ink)
                        .lineLimit(1)
                        .accessibilityLabel(headsUp)
                }
            }
            .frame(minWidth: 180, maxWidth: 360, alignment: .leading)
            Spacer(minLength: 0)
            controls
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(FoveoTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(edge, lineWidth: 1)
        )
        .compositingGroup()
        .shadow(color: .black.opacity(0.18), radius: 14, y: 6)
        .padding(18)
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Foveo Hands")
    }

    private var acting: Bool { state.mode == .running || state.mode == .asking }

    private var edge: Color { acting ? FoveoTheme.accent.opacity(0.55) : FoveoTheme.line }

    @ViewBuilder private var indicator: some View {
        switch state.mode {
        case .running, .asking:
            HandsPulseDot()
        case .idle:
            ZStack {
                Circle().fill(FoveoTheme.accentSoft).frame(width: 14, height: 14)
                Circle().fill(FoveoTheme.accent.opacity(0.55)).frame(width: 7, height: 7)
            }
            .frame(width: 18, height: 18)
        case .paused, .stopped, .handback:
            Image(systemName: state.mode == .handback ? "hand.raised.fill" : (state.mode == .stopped ? "stop.circle.fill" : "pause.circle.fill"))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(FoveoTheme.ink)
        }
    }

    @ViewBuilder private var controls: some View {
        HStack(spacing: 6) {
            if let back = state.backTo {
                HandsPillButton(title: "Back to \(back)", kind: .quiet) { actions.back(back) }
            }
            switch state.mode {
            case .running:
                HandsPillButton(title: "Pause", kind: .quiet, action: actions.pause)
                HandsPillButton(title: "Take Over", kind: .quiet, action: actions.takeOver)
                HandsKeyHint(text: "Esc×2 Stop")
            case .paused:
                HandsPillButton(title: "Resume", kind: .primary, action: actions.resume)
                HandsPillButton(title: "Stop", kind: .quiet, action: actions.stop)
            case .asking:
                HandsPillButton(title: "Allow", kind: .primary) { actions.answer("allow") }
                HandsPillButton(title: "Skip", kind: .quiet) { actions.answer("skip") }
                HandsPillButton(title: "Stop", kind: .quiet) { actions.answer("stop") }
            case .idle, .stopped, .handback:
                EmptyView()
            }
        }
    }
}

struct HandsPillButton: View {
    enum Kind { case primary, quiet }
    let title: String
    let kind: Kind
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(kind == .primary ? FoveoTheme.onAccent : FoveoTheme.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(kind == .primary ? (hover ? FoveoTheme.accentHover : FoveoTheme.accent) : (hover ? FoveoTheme.inset : FoveoTheme.panel))
                )
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct HandsKeyHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium).monospacedDigit())
            .foregroundStyle(FoveoTheme.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(FoveoTheme.line, lineWidth: 1))
    }
}

/// A coral dot that breathes while Foveo acts. Still under Reduce Motion.
struct HandsPulseDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var on = false

    var body: some View {
        ZStack {
            Circle().fill(FoveoTheme.accentSoft).frame(width: 18, height: 18).scaleEffect(on && !reduceMotion ? 1 : 0.7)
            Circle().fill(FoveoTheme.accent).frame(width: 9, height: 9)
        }
        .frame(width: 18, height: 18)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { on = true }
        }
    }
}

/// Coral corner brackets around the control Hands is about to use. A press ripples out from the centre
/// (a short fade instead under Reduce Motion).
struct HandsBracketsView: View {
    let ripple: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var grow = false
    @State private var flash = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                HandsBracketShape()
                    .stroke(FoveoTheme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    .shadow(color: FoveoTheme.accent.opacity(0.35), radius: 3)
                    .opacity(flash ? 0.45 : 1)
                if !reduceMotion {
                    Circle()
                        .stroke(FoveoTheme.accent, lineWidth: 2)
                        .frame(width: 12, height: 12)
                        .scaleEffect(grow ? max(geometry.size.width, geometry.size.height) / 12 : 0.2)
                        .opacity(grow ? 0 : (ripple > 0 ? 0.8 : 0))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .padding(2)
        .onChange(of: ripple) { _, _ in
            if reduceMotion {
                flash = true
                withAnimation(.easeOut(duration: 0.25)) { flash = false }
            } else {
                grow = false
                withAnimation(.easeOut(duration: 0.45)) { grow = true }
            }
        }
    }
}

struct HandsBracketShape: Shape {
    func path(in rect: CGRect) -> Path {
        let arm = min(16, rect.width / 3, rect.height / 3)
        var path = Path()
        for (corner, dx, dy) in [(CGPoint(x: rect.minX, y: rect.minY), 1.0, 1.0), (CGPoint(x: rect.maxX, y: rect.minY), -1.0, 1.0),
                                 (CGPoint(x: rect.minX, y: rect.maxY), 1.0, -1.0), (CGPoint(x: rect.maxX, y: rect.maxY), -1.0, -1.0)] {
            path.move(to: CGPoint(x: corner.x, y: corner.y + dy * arm))
            path.addLine(to: corner)
            path.addLine(to: CGPoint(x: corner.x + dx * arm, y: corner.y))
        }
        return path
    }
}

/// A hosting view that takes the first click, so the pill's buttons work without activating Foveo.
final class HandsHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class HandsPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// When the pill comes on screen, lingers and goes, without a window: the HUD follows it, and tests read it.
/// A finished plan leaves the pill up, calm, for `linger` seconds; a plan that starts in that time carries on
/// in the same pill (no "Done" flash, no hide and show).
struct HandsHUDLifecycle: Equatable {
    static let linger: TimeInterval = 9
    static let fade: TimeInterval = 0.35

    /// Seconds on the clock the hide timer runs on (Dispatch's monotonic one), so a wall clock change can
    /// never strand the pill on screen.
    static var clock: TimeInterval { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000 }

    private(set) var visible = false
    private(set) var hideAt: TimeInterval?
    /// How many times the pill came on screen from hidden.
    private(set) var appearances = 0

    /// True when the pill must come on screen; false when it is already there and only changes in place.
    mutating func show() -> Bool {
        hideAt = nil
        guard !visible else { return false }
        visible = true
        appearances += 1
        return true
    }

    mutating func hide(after seconds: TimeInterval, now: TimeInterval = Self.clock) {
        guard visible else { return }
        hideAt = now + seconds
    }

    /// True when the pill should fade out now: its hide time passed and nothing showed since.
    mutating func due(now: TimeInterval = Self.clock) -> Bool {
        guard visible, let hideAt, now >= hideAt else { return false }
        visible = false
        self.hideAt = nil
        return true
    }

    mutating func hideNow() {
        visible = false
        hideAt = nil
    }
}

/// The two floating windows: the pill and the brackets. Non-activating, on every space, left out of
/// screenshots and Foveo's own captures. The brackets never take a click.
@MainActor
final class HandsHUD: HandsHUDPresenting {
    var actions = HandsPillActions()
    private var pill: HandsPanel?
    private var pillView: HandsHostingView<HandsPillView>?
    private var brackets: HandsPanel?
    private var rippleCount = 0
    private var hideWork: DispatchWorkItem?
    private(set) var lifecycle = HandsHUDLifecycle()
    private(set) var state: HandsHUDState?

    /// For `CaptureController.excludedWindowNumbers`: always listed, since newer macOS versions no longer
    /// honour `sharingType` for every capture path.
    var windowNumbers: [Int] { [pill, brackets].compactMap { $0?.windowNumber }.filter { $0 > 0 } }

    var pillFrame: CGRect? {
        guard let pill, pill.isVisible else { return nil }
        return HandsHUD.topLeft(pill.frame)
    }

    static func topLeft(_ frame: CGRect) -> CGRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }

    private static func panel(clickThrough: Bool) -> HandsPanel {
        let panel = HandsPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.configureAsOverlay(level: .statusBar, sharing: .none, ignoresMouse: clickThrough)
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        return panel
    }

    func show(_ state: HandsHUDState) {
        hideWork?.cancel()
        hideWork = nil
        let ripple = state.ripple && (self.state?.ripple != true || self.state?.target != state.target)
        self.state = state
        let appearing = lifecycle.show()
        let pill = self.pill ?? Self.panel(clickThrough: false)
        self.pill = pill
        // One hosting view for the pill's life: a new state updates it in place, so nothing redraws from
        // scratch (the pulse keeps its rhythm) between steps or between plans.
        let root = HandsPillView(state: state, actions: actions)
        let view: HandsHostingView<HandsPillView>
        if let existing = pillView {
            existing.rootView = root
            view = existing
        } else {
            view = HandsHostingView(rootView: root)
            pillView = view
            pill.contentView = view
        }
        let size = view.fittingSize
        let screen = screen(for: state.target) ?? NSScreen.main ?? NSScreen.screens.first
        if let screen {
            let visible = screen.visibleFrame
            let frame = CGRect(x: visible.midX - size.width / 2, y: visible.maxY - size.height + 6, width: size.width, height: size.height)
            if pill.frame != frame { pill.setFrame(frame, display: true) }
        }
        // A fade that had begun stops where it is and comes back.
        pill.animator().alphaValue = 1
        if appearing || !pill.isVisible { pill.alphaValue = 1; pill.orderFrontRegardless() }

        if let target = state.target, state.mode == .running || state.mode == .asking {
            if ripple { rippleCount += 1 }
            let brackets = self.brackets ?? Self.panel(clickThrough: true)
            self.brackets = brackets
            brackets.contentView = NSHostingView(rootView: HandsBracketsView(ripple: rippleCount))
            brackets.setFrame(target.insetBy(dx: -6, dy: -6), display: true)
            brackets.orderFrontRegardless()
        } else {
            brackets?.orderOut(nil)
        }
    }

    /// Lingers, then fades out, unless another state shows first.
    func hide(after seconds: TimeInterval) {
        hideWork?.cancel()
        lifecycle.hide(after: seconds)
        brackets?.orderOut(nil)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.lifecycle.due() else { return }
            self.fadeOut()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func fadeOut() {
        guard let pill else { return }
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = HandsHUDLifecycle.fade
            pill.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Shown again while fading: it stays.
                guard let self, !self.lifecycle.visible else { return }
                self.pill?.orderOut(nil)
                self.pill?.alphaValue = 1
                self.state = nil
            }
        })
    }

    /// Hides at once (Stop, Hands turned off, the HUD going away), before the HUD can be released with its
    /// panels still on screen.
    func hideNow() {
        hideWork?.cancel()
        hideWork = nil
        lifecycle.hideNow()
        pill?.orderOut(nil)
        brackets?.orderOut(nil)
        state = nil
    }

    private func screen(for target: CGRect?) -> NSScreen? {
        guard let target else { return nil }
        return NSScreen.screens.first { $0.frame.intersects(target) }
    }
}
