import AppKit
import SwiftUI

/// What the bar's buttons do. Set by `HandsService`; the bar itself decides nothing. Every one is a real click:
/// the bar never takes keyboard focus, so nothing here has a shortcut (least of all Allow).
struct HandsPillActions {
    var pause: () -> Void = {}
    var resume: () -> Void = {}
    var stop: () -> Void = {}
    var end: () -> Void = {}
    var answer: (String, UUID) -> Void = { _, _ in }
    var back: () -> Void = {}
    var holdNewPlans: (Bool) -> Void = { _ in }
    var showTucked: () -> Void = {}
    var switchSpace: () -> Void = {}
    var hover: (Bool) -> Void = { _ in }
}

/// The session bar: one capsule for the whole session. A slow pulse while Foveo acts,
/// plain ink once the person has control, a still soft dot while the agent thinks, and a card when it asks.
struct HandsBarView: View {
    let snapshot: HandsSessionSnapshot
    var actions = HandsPillActions()
    /// Placement found no clear spot: a dot in a corner until the step is done.
    var dot = false
    /// Includes room for the shadow, so the actual window fits the visible screen.
    var availableWidth: CGFloat = 518
    private var width: CGFloat { min(490, max(260, availableWidth - 28)) }
    private var compact: Bool { width < 430 }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let spring = Animation.spring(response: 0.3, dampingFraction: 0.85)

    private var collapsed: Bool { dot || (snapshot.state == .idle && !snapshot.expanded) }

    var body: some View {
        Group {
            if collapsed { dotView }
            else if snapshot.state == .asking { card }
            else { capsule }
        }
        .compositingGroup()
        .shadow(color: .black.opacity(0.18), radius: 12, y: 5)
        .padding(14)
        .fixedSize()
        .animation(reduceMotion ? nil : Self.spring, value: collapsed)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Foveo Hands")
    }

    // MARK: Dot

    private var dotView: some View {
        ZStack {
            Circle().fill(FoveoTheme.card)
            Circle().strokeBorder(FoveoTheme.line, lineWidth: 1)
            if snapshot.state == .acting || snapshot.state == .asking { HandsPulseDot() } else { HandsStillDot() }
        }
        .frame(width: HandsPillPlacement.dot, height: HandsPillPlacement.dot)
        .contentShape(Circle())
        .onHover { actions.hover($0) }
        .accessibilityLabel(snapshot.title)
    }

    // MARK: Capsule

    // Keep the goal steady through bookkeeping. For a meaningful change, show the actual action.
    private var summary: String {
        switch snapshot.state {
        case .acting:
            guard let work = snapshot.acting else { return "Working" }
            return work.change ?? (work.intent.isEmpty ? "Working" : work.intent)
        case .looking, .thinking, .idle:
            if snapshot.unconfirmed && snapshot.state != .looking { return compact ? "Unconfirmed" : snapshot.title }
            return snapshot.holdNewPlans ? "New plans paused" : "Working with \(snapshot.agent)"
        case .paused: return snapshot.handback ? "Your turn" : (compact ? "Paused" : "You have control")
        default: return snapshot.title
        }
    }

    private var explanation: String {
        if let work = snapshot.acting, snapshot.state == .acting {
            return [work.intent, work.change, work.note].compactMap { $0 }.joined(separator: "\n")
        }
        return snapshot.detail ?? summary
    }

    private var capsule: some View {
        HStack(spacing: compact ? 5 : 8) {
            indicator
            Text(summary)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(explanation)
                .accessibilityHint(explanation)
            if snapshot.state == .acting, let progress = snapshot.acting?.progress {
                Text(progress).font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(FoveoTheme.secondary).fixedSize().accessibilityLabel("Step \(progress)")
            }
            if snapshot.state == .thinking && !compact && !snapshot.unconfirmed { HandsElapsed(since: snapshot.since) }
            if snapshot.state != .ended {
                if snapshot.tucked > 0 {
                    Button(action: actions.showTucked) {
                        Label("\(snapshot.tucked)", systemImage: "macwindow.on.rectangle")
                    }.buttonStyle(.plain).font(.system(size: 12)).help("Show \(snapshot.tucked) tucked windows")
                        .accessibilityLabel("Show \(snapshot.tucked) tucked windows")
                }
                if let app = snapshot.otherSpace {
                    Button(action: actions.switchSpace) { Image(systemName: "rectangle.2.swap") }
                        .buttonStyle(.plain).help("Switch to \(app) on another desktop")
                }
                if let back = snapshot.backTo {
                    Button(action: actions.back) { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.plain).help("Back to \(back)")
                }
            }
            controls.fixedSize()
        }
        .foregroundStyle(FoveoTheme.ink)
        .padding(.leading, compact ? 9 : 13).padding(.trailing, 8)
        .frame(width: width, height: 42)
        .background(Capsule().fill(FoveoTheme.card))
        .overlay(Capsule().strokeBorder(FoveoTheme.line, lineWidth: 1))
        .clipShape(Capsule())
        .onHover { if snapshot.state == .idle { actions.hover($0) } }
    }

    @ViewBuilder private var indicator: some View {
        switch snapshot.state {
        case .acting: HandsPulseDot()
        case .thinking, .idle, .off, .looking: HandsStillDot()
        case .asking: Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        case .paused:
            Image(systemName: snapshot.handback ? "hand.raised.fill" : "pause.circle.fill")
                .font(.system(size: 15, weight: .semibold)).foregroundStyle(FoveoTheme.ink).frame(width: 18, height: 18)
        case .ended:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 15, weight: .semibold)).foregroundStyle(FoveoTheme.secondary)
                .frame(width: 18, height: 18)
        }
    }

    @ViewBuilder private var controls: some View {
        HStack(spacing: 4) {
            switch snapshot.state {
            case .looking, .thinking, .idle:
                HandsPillButton(title: snapshot.holdNewPlans ? "Resume" : (compact ? "Pause" : "Pause plans"), kind: .quiet) {
                    actions.holdNewPlans(!snapshot.holdNewPlans)
                }.help("Pause or resume new plans")
                HandsPillButton(title: "End", kind: .quiet, action: actions.end)
            case .acting:
                HandsPillButton(title: "Pause", kind: .quiet, action: actions.pause)
                    .help("Pause and take over")
                HandsPillButton(title: "Stop", kind: .quiet, action: actions.stop).help("Stop · Esc twice")
                if !compact { HandsKeyHint(text: "Esc×2") }
            case .paused:
                HandsPillButton(title: "Resume", kind: .primary, action: actions.resume)
                HandsPillButton(title: "End", kind: .quiet, action: actions.end)
            case .asking, .ended, .off:
                EmptyView()
            }
        }
    }

    // MARK: Asking card

    private var card: some View {
        let asking = snapshot.asking
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                indicator.font(.system(size: 19))
                VStack(alignment: .leading, spacing: 1) {
                    Text(asking.map { $0.intent.isEmpty ? "Foveo Hands" : $0.intent } ?? "Foveo Hands")
                        .font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary).lineLimit(1)
                        .help(asking?.intent ?? "")
                    Text(snapshot.title)
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(FoveoTheme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                if let asking { HandsCountdown(deadline: asking.deadline) }
            }
            if let why = asking?.why, !why.isEmpty {
                Text(why).font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if asking?.menuClosed == true {
                Text("Foveo closed the menu to ask. Allow reopens it and chooses the item.")
                    .font(.system(size: 11.5, weight: .medium)).foregroundStyle(FoveoTheme.secondary)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if let headsUp = asking?.headsUp {
                Label(headsUp, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(FoveoTheme.ink)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(headsUp)
            }
            HStack(spacing: 6) {
                if let progress = asking?.progress {
                    Text("Step \(progress)").font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(FoveoTheme.tertiary)
                }
                Spacer(minLength: 0)
                HandsPillButton(title: "Stop", kind: .quiet) { if let asking { actions.answer("stop", asking.questionID) } }
                HandsPillButton(title: "Skip", kind: .quiet) { if let asking { actions.answer("skip", asking.questionID) } }
                HandsPillButton(title: "Allow", kind: .primary) { if let asking { actions.answer("allow", asking.questionID) } }
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(width: min(410, width), alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(FoveoTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.orange.opacity(0.45), lineWidth: 1))
    }
}

/// The still, soft dot while the agent thinks.
struct HandsStillDot: View {
    var body: some View {
        ZStack {
            Circle().fill(Color.teal.opacity(0.15)).frame(width: 14, height: 14)
            Circle().fill(Color.teal.opacity(0.7)).frame(width: 7, height: 7)
        }
        .frame(width: 18, height: 18)
    }
}

/// How long the agent has been thinking, once it is more than a moment.
struct HandsElapsed: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = Int(context.date.timeIntervalSince(since))
            if TimeInterval(seconds) >= HandsSessionMachine.elapsedAfter {
                Text(Self.text(seconds)).font(.system(size: 11.5, weight: .medium).monospacedDigit()).foregroundStyle(FoveoTheme.tertiary)
            }
        }
    }

    static func text(_ seconds: Int) -> String {
        seconds < 60 ? "\(seconds)s" : seconds < 3600 ? "\(seconds / 60)m \(String(format: "%02d", seconds % 60))s" : "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }
}

/// A ring that runs down in a question's last minute, so a timeout is never a surprise. Nothing before that.
struct HandsCountdown: View {
    let deadline: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = deadline.timeIntervalSince(context.date)
            if left <= 60 {
                ZStack {
                    Circle().stroke(FoveoTheme.line, lineWidth: 2.5)
                    Circle().trim(from: 0, to: max(0, left) / 60)
                        .stroke(Color.orange, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(max(0, Int(left.rounded(.up))))").font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(FoveoTheme.secondary)
                }
                .frame(width: 26, height: 26)
                .accessibilityLabel("\(max(0, Int(left))) seconds left to answer")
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
                .lineLimit(1)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(FoveoTheme.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(kind == .primary ? Color.teal.opacity(hover ? 0.32 : 0.19) : (hover ? FoveoTheme.inset : FoveoTheme.panel))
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

/// A soft dot that breathes while Foveo acts. Still under Reduce Motion.
struct HandsPulseDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var on = false

    var body: some View {
        ZStack {
            Circle().fill(Color.teal.opacity(0.15)).frame(width: 18, height: 18).scaleEffect(on && !reduceMotion ? 1 : 0.7)
            Circle().fill(Color.teal).frame(width: 9, height: 9)
        }
        .frame(width: 18, height: 18)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.65).repeatForever(autoreverses: true)) { on = true }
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

/// The bar and the brackets: non-activating, on every Space, left out of screenshots and Foveo's own captures.
/// The brackets never take a click. One hosting view for the whole session: a new snapshot updates it in place.
@MainActor
final class HandsHUD: HandsSessionPresenting {
    static let fade: TimeInterval = 0.35
    static let glide: TimeInterval = 0.22

    var actions = HandsPillActions()
    /// Where the bar is now (top-left global points), for the takeover gate.
    var onFrame: (CGRect?) -> Void = { _ in }
    private var pill: HandsPanel?
    private var pillView: HandsHostingView<HandsBarView>?
    private var brackets: HandsPanel?
    private var rippleCount = 0
    private var fading = false
    private(set) var snapshot = HandsSessionSnapshot()
    private(set) var anchor: HandsPillPlacement.Anchor = .topCenter
    private var keepOut = [CGRect]()
    private var keepOutStep: String?
    /// Where the bar is going (Cocoa points): the gate uses it at once, not halfway through the glide.
    private var placed: CGRect?

    /// For `CaptureController.excludedWindowNumbers`: always listed, since newer macOS versions no longer
    /// honour `sharingType` for every capture path.
    var windowNumbers: [Int] { [pill, brackets].compactMap { $0?.windowNumber }.filter { $0 > 0 } }

    var pillFrame: CGRect? {
        guard let pill, pill.isVisible, !fading, let placed else { return nil }
        return HandsHUD.topLeft(placed)
    }

    static func topLeft(_ frame: CGRect) -> CGRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return CGRect(x: frame.minX, y: height - frame.maxY, width: frame.width, height: frame.height)
    }

    private static func panel(clickThrough: Bool) -> HandsPanel {
        let panel = HandsPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.configureAsOverlay(level: .statusBar, sharing: .none, ignoresMouse: clickThrough)
        // On every Space and over full-screen apps, never in Mission Control's window cycle, never moved by it.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        return panel
    }

    func render(_ snapshot: HandsSessionSnapshot) {
        let ripple = snapshot.acting?.ripple == true && (self.snapshot.acting?.ripple != true || self.snapshot.acting?.target != snapshot.acting?.target)
        let fresh = self.snapshot.state == .off
        self.snapshot = snapshot
        guard snapshot.state != .off else { return fadeOut() }
        if fresh { anchor = .topCenter }
        // A dodge holds for the step it was made for.
        if !keepOut.isEmpty, snapshot.state != .acting || snapshot.acting?.step != keepOutStep {
            keepOut = []
            keepOutStep = nil
        }
        place()
        let target = snapshot.acting?.target ?? snapshot.asking?.target
        if let target, snapshot.state == .acting || snapshot.state == .asking {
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

    func dodge(_ keepOut: [CGRect]) -> CGRect? {
        self.keepOut = keepOut
        keepOutStep = snapshot.acting?.step
        if snapshot.state != .off { place() }
        return pillFrame
    }

    /// Measures the bar, picks its place on the display Foveo works on, and glides it there.
    private func place() {
        let pill = self.pill ?? Self.panel(clickThrough: false)
        self.pill = pill
        let view: HandsHostingView<HandsBarView>
        if let existing = pillView { view = existing } else {
            view = HandsHostingView(rootView: HandsBarView(snapshot: snapshot, actions: actions))
            pillView = view
            pill.contentView = view
        }
        guard let screen = screen() else { return }
        let available = screen.visibleFrame.width - 2 * HandsPillPlacement.margin
        view.rootView = HandsBarView(snapshot: snapshot, actions: actions, availableWidth: available)
        let full = view.fittingSize
        let visible = Self.topLeft(screen.visibleFrame)
        anchor = HandsPillPlacement.choose(screen: visible, size: full, keepOut: keepOut, current: anchor)
        var size = full
        if anchor.isDot {
            view.rootView = HandsBarView(snapshot: snapshot, actions: actions, dot: true)
            size = view.fittingSize
        }
        let frame = Self.cocoa(HandsPillPlacement.frame(anchor, screen: visible, size: size))
        let moving = pill.isVisible && !fading && placed != nil && placed != frame
        placed = frame
        fading = false
        if moving {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                // A cross-fade instead of a glide.
                pill.alphaValue = 0
                pill.setFrame(frame, display: true)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.glide
                    pill.animator().alphaValue = 1
                }
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.glide
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
                    pill.animator().setFrame(frame, display: true)
                }
            }
        } else if pill.frame != frame {
            pill.setFrame(frame, display: true)
        }
        // A fade that had begun stops where it is and comes back.
        pill.animator().alphaValue = 1
        if !pill.isVisible { pill.alphaValue = 1; pill.orderFrontRegardless() }
        onFrame(pillFrame)
    }

    private static func cocoa(_ frame: CGRect) -> CGRect { topLeft(frame) }

    private func screen() -> NSScreen? {
        let points = keepOut.map { CGPoint(x: $0.midX, y: $0.midY) }
        let cocoaTargets = [snapshot.acting?.target, snapshot.asking?.target].compactMap { $0 }
        if let first = points.first, let found = NSScreen.screens.first(where: { Self.topLeft($0.frame).contains(first) }) { return found }
        if let target = cocoaTargets.first, let found = NSScreen.screens.first(where: { $0.frame.intersects(target) }) { return found }
        if let placed, let found = NSScreen.screens.first(where: { $0.frame.intersects(placed) }) { return found }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func fadeOut() {
        brackets?.orderOut(nil)
        keepOut = []
        guard let pill, pill.isVisible else { return onFrame(nil) }
        fading = true
        onFrame(nil)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.fade
            pill.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Shown again while fading: it stays.
                guard let self, self.fading else { return }
                self.fading = false
                self.placed = nil
                self.pill?.orderOut(nil)
                self.pill?.alphaValue = 1
            }
        })
    }

    /// Hides at once (Hands turned off, the HUD going away), before the HUD can be released with its panels
    /// still on screen.
    func hideNow() {
        fading = false
        placed = nil
        snapshot = HandsSessionSnapshot()
        pill?.orderOut(nil)
        brackets?.orderOut(nil)
        onFrame(nil)
    }
}
