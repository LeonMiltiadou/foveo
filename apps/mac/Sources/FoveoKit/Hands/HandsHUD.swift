import AppKit
import SwiftUI

/// What the bar's buttons do. Set by `HandsService`; the bar itself decides nothing. Every one is a real click:
/// the bar never takes keyboard focus until the user explicitly opens the inline steer input, so nothing here has
/// a shortcut (least of all Allow).
struct HandsPillActions {
    var pause: () -> Void = {}
    var resume: () -> Void = {}
    var resumeWithNote: (String?) -> Void = { _ in }
    var stop: () -> Void = {}
    var stopWithNote: (String?) -> Void = { _ in }
    var end: () -> Void = {}
    var answer: (String, UUID, String?) -> Void = { _, _, _ in }
    var sendNote: (String) -> Void = { _ in }
    var back: () -> Void = {}
    var holdNewPlans: (Bool) -> Void = { _ in }
    var showTucked: () -> Void = {}
    var jumpToWindow: () -> Void = {}
    var toggleDrawer: () -> Void = {}
    var closeDrawer: () -> Void = {}
    var hover: (Bool) -> Void = { _ in }
    var editingNote: (Bool) -> Void = { _ in }
    var dragChanged: () -> Void = {}
    var dragEnded: () -> Void = {}
}

/// Native macOS frosted glass backing (`.hudWindow` vibrancy).
struct HandsVisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
    }
}

/// Shared frosted glass surface with subtle top specular hairline and adaptive tint.
struct HandsGlassBackground<S: InsettableShape>: View {
    let shape: S
    var accentBorder = false

    var body: some View {
        ZStack {
            HandsVisualEffectView(material: .hudWindow)
                .clipShape(shape)
            shape.fill(Color(nsColor: FoveoTheme.glass).opacity(0.42))
            shape.strokeBorder(
                LinearGradient(
                    colors: [Color.white.opacity(0.45), FoveoTheme.line, Color.black.opacity(0.08)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.75
            )
            shape.strokeBorder(
                accentBorder ? FoveoTheme.accent.opacity(0.48) : FoveoTheme.line,
                lineWidth: accentBorder ? 1 : 0.75
            )
        }
    }
}

/// The session bar: one frosted glass Dynamic-Island capsule for the whole session.
/// Single Foveo coral accent throughout; clicking expands the live step drawer; Pause and Skip
/// offer an inline 1-line steer note returned as `user_note`.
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
    @State private var noteDraft = ""
    @State private var noteActive = false
    @FocusState private var noteFocused: Bool

    static let spring = Animation.spring(response: 0.3, dampingFraction: 0.85)

    private var collapsed: Bool {
        if snapshot.state == .paused || snapshot.state == .asking { return false }
        return dot || (snapshot.state == .idle && !snapshot.expanded)
    }
    private var canExpandDrawer: Bool {
        ![.off, .ended, .asking].contains(snapshot.state)
            && (!snapshot.recentSteps.isEmpty || snapshot.activeWindow != nil || snapshot.tucked > 0)
    }

    var body: some View {
        Group {
            if collapsed { dotView }
            else if snapshot.state == .asking { card }
            else { island }
        }
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        .padding(14)
        .fixedSize()
        .animation(reduceMotion ? nil : Self.spring, value: collapsed)
        .animation(reduceMotion ? nil : Self.spring, value: snapshot.drawerOpen)
        .onChange(of: snapshot.state) { _, next in
            if next != .paused && next != .asking {
                clearNoteEditor()
            }
        }
        .onChange(of: snapshot.asking?.questionID) { _, _ in
            clearNoteEditor()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Foveo Hands")
    }

    private func clearNoteEditor() {
        noteDraft = ""
        if noteActive || noteFocused {
            noteActive = false
            noteFocused = false
            actions.editingNote(false)
        }
    }

    private func beginNoteEditing() {
        noteActive = true
        actions.editingNote(true)
        DispatchQueue.main.async { noteFocused = true }
    }

    private func submitPausedNote() {
        let trimmed = noteDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        clearNoteEditor()
        actions.sendNote(trimmed)
    }

    // MARK: Dot

    private var dotView: some View {
        ZStack {
            HandsGlassBackground(shape: Circle())
            if snapshot.state == .acting || snapshot.state == .asking { HandsPulseDot() } else { HandsStillDot() }
        }
        .frame(width: HandsPillPlacement.dot, height: HandsPillPlacement.dot)
        .contentShape(Circle())
        .onHover { actions.hover($0) }
        .gesture(
            DragGesture(minimumDistance: 5)
                .onChanged { _ in actions.dragChanged() }
                .onEnded { _ in actions.dragEnded() }
        )
        .accessibilityLabel(snapshot.title)
    }

    // MARK: Capsule + expandable Dynamic-Island drawer

    // Keep the goal steady through bookkeeping. For a meaningful change, show the actual action.
    private var summary: String {
        switch snapshot.state {
        case .acting:
            guard let work = snapshot.acting else { return "Working" }
            return work.change ?? (work.intent.isEmpty ? "Working" : work.intent)
        case .looking, .thinking, .idle:
            if snapshot.unconfirmed && snapshot.state != .looking { return compact ? "Unconfirmed" : snapshot.title }
            return snapshot.holdNewPlans ? "New plans paused" : "Working with \(snapshot.agent)"
        case .paused:
            if snapshot.handback {
                if let secureApp = snapshot.secureInputApp, !secureApp.isEmpty {
                    return compact ? "Password in \(secureApp)" : "Password box active in \(secureApp)"
                }
                return "Your turn"
            }
            return compact ? "Paused" : "You have control"
        default: return snapshot.title
        }
    }

    private var explanation: String {
        if let work = snapshot.acting, snapshot.state == .acting {
            return [work.intent, work.change, work.note].compactMap { $0 }.joined(separator: "\n")
        }
        return snapshot.detail ?? summary
    }

    private var showsPausedSteerRow: Bool { snapshot.state == .paused && !snapshot.handback }

    private var island: some View {
        let expanded = snapshot.drawerOpen || showsPausedSteerRow
        let corner: CGFloat = expanded ? 18 : 21
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            capsuleHeader
                .frame(width: width, height: 42)
            if showsPausedSteerRow {
                Hairline().padding(.horizontal, 12)
                pausedSteerRow
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .frame(width: width, height: 34)
            }
            if snapshot.drawerOpen {
                Hairline().padding(.horizontal, 12)
                drawerContent
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(width: width, alignment: .leading)
            }
        }
        .foregroundStyle(FoveoTheme.ink)
        .background(HandsGlassBackground(shape: shape))
        .clipShape(shape)
        .onHover { if snapshot.state == .idle { actions.hover($0) } }
    }

    private var capsuleHeader: some View {
        HStack(spacing: compact ? 5 : 8) {
            HStack(spacing: compact ? 5 : 8) {
                indicator
                Text(summary)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help(explanation)
                    .accessibilityHint(explanation)
                if canExpandDrawer {
                    Image(systemName: snapshot.drawerOpen ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(FoveoTheme.tertiary)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if canExpandDrawer || snapshot.drawerOpen { actions.toggleDrawer() }
            }
            .gesture(
                DragGesture(minimumDistance: 5)
                    .onChanged { _ in actions.dragChanged() }
                    .onEnded { _ in actions.dragEnded() }
            )
            if snapshot.state == .acting, let progress = snapshot.acting?.progress {
                Text(progress).font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(FoveoTheme.accent).fixedSize().accessibilityLabel("Step \(progress)")
            }
            if snapshot.state == .thinking && !compact && !snapshot.unconfirmed { HandsElapsed(since: snapshot.since) }
            if snapshot.state != .ended {
                if snapshot.tucked > 0 {
                    Button(action: actions.showTucked) {
                        Label("\(snapshot.tucked)", systemImage: "macwindow.on.rectangle")
                    }.buttonStyle(.plain).font(.system(size: 12)).help("Show \(snapshot.tucked) tucked windows")
                        .accessibilityLabel("Show \(snapshot.tucked) tucked windows")
                }
                if let back = snapshot.backTo {
                    Button(action: actions.back) { Image(systemName: "arrow.uturn.backward") }
                        .buttonStyle(.plain).help("Back to \(back)")
                }
            }
            controls.fixedSize()
        }
        .padding(.leading, compact ? 9 : 13).padding(.trailing, 8)
    }

    // MARK: Inline steer row (Paused)

    private var pausedSteerRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "text.bubble")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(FoveoTheme.accent)
            if noteActive {
                TextField("Tell agent what to do instead…", text: $noteDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundStyle(FoveoTheme.ink)
                    .focused($noteFocused)
                    .onSubmit { submitPausedNote() }
                    .onExitCommand { clearNoteEditor() }
                    .accessibilityLabel("Tell agent what to do instead")
                if !noteDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    HandsPillButton(title: "Send", kind: .primary, action: submitPausedNote)
                        .help("Send note to agent and stop this plan")
                }
            } else {
                Button(action: beginNoteEditing) {
                    Text(noteDraft.isEmpty ? "Tell agent what to do instead…" : noteDraft)
                        .font(.system(size: 12))
                        .foregroundStyle(noteDraft.isEmpty ? FoveoTheme.secondary : FoveoTheme.ink)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Tell agent what to do instead")
            }
        }
    }

    // MARK: Expandable Dynamic-Island live drawer

    private var drawerContent: some View {
        VStack(alignment: .leading, spacing: 8) {
            if snapshot.recentSteps.isEmpty {
                Text(snapshot.detail ?? "No steps recorded yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(FoveoTheme.secondary)
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(snapshot.recentSteps.suffix(HandsSessionSnapshot.maxDrawerSteps)) { item in
                        HStack(spacing: 8) {
                            stepStatusIcon(item.status)
                                .frame(width: 14, height: 14)
                            Text(item.description)
                                .font(.system(size: 12, weight: item.status == .running ? .semibold : .regular))
                                .foregroundStyle(item.status == .running ? FoveoTheme.ink : FoveoTheme.secondary)
                                .lineLimit(1).truncationMode(.tail)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let ms = item.durationMs {
                                Text(Self.formatDuration(ms))
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    .foregroundStyle(FoveoTheme.tertiary)
                            }
                        }
                    }
                }
            }
            if snapshot.activeWindow != nil || snapshot.tucked > 0 {
                HStack(spacing: 8) {
                    if let active = snapshot.activeWindow {
                        HandsPillButton(title: "Jump to \(active.app)", kind: .quiet, action: actions.jumpToWindow)
                            .help("Bring \(active.app) to the front")
                    }
                    if snapshot.tucked > 0 {
                        HandsPillButton(title: "Show tucked windows (\(snapshot.tucked))", kind: .quiet, action: actions.showTucked)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            }
        }
    }

    @ViewBuilder private func stepStatusIcon(_ status: HandsStepLogItem.Status) -> some View {
        switch status {
        case .running:
            Circle().fill(FoveoTheme.accent).frame(width: 7, height: 7)
        case .ok:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(FoveoTheme.ready)
        case .skipped:
            Image(systemName: "forward.circle.fill").font(.system(size: 12)).foregroundStyle(FoveoTheme.secondary)
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(FoveoTheme.danger)
        }
    }

    static func formatDuration(_ ms: Int) -> String {
        ms < 1000 ? "\(ms)ms" : String(format: "%.1fs", Double(ms) / 1000.0)
    }

    @ViewBuilder private var indicator: some View {
        switch snapshot.state {
        case .acting: HandsPulseDot()
        case .thinking, .idle, .off, .looking: HandsStillDot()
        case .asking:
            Image(systemName: "questionmark.circle.fill")
                .foregroundStyle(FoveoTheme.accent)
        case .paused:
            Image(systemName: snapshot.handback ? "hand.raised.fill" : "pause.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(snapshot.handback ? FoveoTheme.accent : FoveoTheme.ink)
                .frame(width: 18, height: 18)
        case .ended:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(FoveoTheme.ready)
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
                HandsPillButton(title: "Resume", kind: .primary) {
                    let note = HandsRules.sanitizeUserNote(noteDraft)
                    clearNoteEditor()
                    if let note { actions.resumeWithNote(note) } else { actions.resume() }
                }
                HandsPillButton(title: "End", kind: .quiet) {
                    let note = HandsRules.sanitizeUserNote(noteDraft)
                    clearNoteEditor()
                    if let note { actions.stopWithNote(note) } else { actions.end() }
                }
            case .asking, .ended, .off:
                EmptyView()
            }
        }
    }

    // MARK: Asking card

    private var card: some View {
        let asking = snapshot.asking
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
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
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 5)
                    .onChanged { _ in actions.dragChanged() }
                    .onEnded { _ in actions.dragEnded() }
            )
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
                Image(systemName: "text.bubble")
                    .font(.system(size: 11))
                    .foregroundStyle(FoveoTheme.accent)
                if noteActive {
                    TextField("Tell agent what to do instead (on Skip/Stop)…", text: $noteDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                        .foregroundStyle(FoveoTheme.ink)
                        .focused($noteFocused)
                        .onExitCommand { clearNoteEditor() }
                        .accessibilityLabel("Tell agent what to do instead")
                } else {
                    Button(action: beginNoteEditing) {
                        Text(noteDraft.isEmpty ? "Tell agent what to do instead (optional on Skip)…" : noteDraft)
                            .font(.system(size: 11.5))
                            .foregroundStyle(noteDraft.isEmpty ? FoveoTheme.tertiary : FoveoTheme.ink)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Tell agent what to do instead")
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(FoveoTheme.ink.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(FoveoTheme.line, lineWidth: 0.75))
            HStack(spacing: 6) {
                if let progress = asking?.progress {
                    Text("Step \(progress)").font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundStyle(FoveoTheme.tertiary)
                }
                Spacer(minLength: 0)
                HandsPillButton(title: "Stop", kind: .quiet) {
                    let note = HandsRules.sanitizeUserNote(noteDraft)
                    clearNoteEditor()
                    if let asking { actions.answer("stop", asking.questionID, note) }
                }
                HandsPillButton(title: "Skip", kind: .quiet) {
                    let note = HandsRules.sanitizeUserNote(noteDraft)
                    clearNoteEditor()
                    if let asking { actions.answer("skip", asking.questionID, note) }
                }
                HandsPillButton(title: "Allow", kind: .primary) {
                    clearNoteEditor()
                    if let asking { actions.answer("allow", asking.questionID, nil) }
                }
            }
            .padding(.top, 2)
        }
        .padding(14)
        .frame(width: min(410, width), alignment: .leading)
        .background(HandsGlassBackground(shape: shape, accentBorder: true))
        .clipShape(shape)
    }
}

/// The still, soft coral dot while the agent thinks.
struct HandsStillDot: View {
    var body: some View {
        ZStack {
            Circle().fill(FoveoTheme.accent.opacity(0.16)).frame(width: 14, height: 14)
            Circle().fill(FoveoTheme.accent.opacity(0.75)).frame(width: 7, height: 7)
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
                        .stroke(left <= 10 ? FoveoTheme.danger : FoveoTheme.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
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
                .foregroundStyle(kind == .primary ? FoveoTheme.onAccent : FoveoTheme.ink)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule().fill(
                        kind == .primary
                            ? (hover ? FoveoTheme.accentHover : FoveoTheme.accent)
                            : FoveoTheme.ink.opacity(hover ? 0.13 : 0.06)
                    )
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

/// A soft coral dot that breathes while Foveo acts. Still under Reduce Motion.
struct HandsPulseDot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var on = false

    var body: some View {
        ZStack {
            Circle().fill(FoveoTheme.accent.opacity(0.22)).frame(width: 18, height: 18).scaleEffect(on && !reduceMotion ? 1 : 0.7)
            Circle().fill(FoveoTheme.accent).frame(width: 9, height: 9)
        }
        .frame(width: 18, height: 18)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.65).repeatForever(autoreverses: true)) { on = true }
        }
    }
}

/// Calm click-through soft coral outline around the window Hands is driving.
struct HandsHaloView: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(FoveoTheme.accent.opacity(0.68), lineWidth: 2.5)
            .shadow(color: FoveoTheme.accent.opacity(0.28), radius: 5)
            .padding(4)
            .allowsHitTesting(false)
    }
}

/// Non-blocking action trail: click ripple, drag stroke fade, and subtle step chip (0ms step latency).
struct HandsTrailView: View {
    let trail: HandsActionTrail
    let box: CGRect
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animate = false

    private func localPoint(_ cocoaPoint: CGPoint) -> CGPoint {
        CGPoint(x: cocoaPoint.x - box.minX, y: box.maxY - cocoaPoint.y)
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch trail.kind {
            case .click(let point):
                let local = localPoint(point)
                if !reduceMotion {
                    Circle()
                        .stroke(FoveoTheme.accent, lineWidth: 2.5)
                        .frame(width: 18, height: 18)
                        .scaleEffect(animate ? 2.4 : 0.35)
                        .opacity(animate ? 0 : 0.85)
                        .position(local)
                }
                if let label = trail.label, !label.isEmpty {
                    chip(label).position(x: local.x, y: max(18, local.y - 26))
                }
            case .drag(let points):
                if points.count >= 2 {
                    let mapped = points.map(localPoint)
                    Path { path in
                        path.move(to: mapped[0])
                        for p in mapped.dropFirst() { path.addLine(to: p) }
                    }
                    .stroke(FoveoTheme.accent.opacity(animate ? 0 : 0.72), style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    if let last = mapped.last, let label = trail.label, !label.isEmpty {
                        chip(label).position(x: last.x, y: max(18, last.y - 24))
                    }
                }
            case .step(let point):
                if let label = trail.label, !label.isEmpty {
                    let local = localPoint(point)
                    chip(label).position(x: local.x, y: max(18, local.y - 22))
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear {
            withAnimation(.easeOut(duration: reduceMotion ? 0.2 : 0.55)) { animate = true }
        }
    }

    private func chip(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(FoveoTheme.onAccent)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(FoveoTheme.accent.opacity(0.92)))
            .shadow(color: .black.opacity(0.18), radius: 4, y: 2)
            .opacity(animate ? 0 : 1)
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
    /// Enabled only while the user explicitly types into the inline steer note field.
    var allowsKey = false
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
}

/// Thread-safe registry of active HUD overlay window numbers so `HandsShot` always excludes them.
private final class HandsOverlayRegistry: @unchecked Sendable {
    static let shared = HandsOverlayRegistry()
    private let lock = NSLock()
    private var ids = Set<CGWindowID>()

    func current() -> Set<CGWindowID> { lock.withLock { ids } }
    func set(_ next: Set<CGWindowID>) { lock.withLock { ids = next } }
    func clear() { lock.withLock { ids.removeAll() } }
}

/// The bar, active-window halo, brackets, and 0ms action trails: non-activating, on every Space,
/// strictly excluded from screenshots, ScreenCaptureKit, and Foveo's own captures.
@MainActor
final class HandsHUD: HandsSessionPresenting {
    static let fade: TimeInterval = 0.35
    static let glide: TimeInterval = 0.22
    /// Just above the menu bar / status window level so the pill stays visible above
    /// full-screen apps and menu bars without colliding with pop-up menu window layers.
    static let pillLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)

    nonisolated static func activeOverlayWindowIDs() -> Set<CGWindowID> {
        HandsOverlayRegistry.shared.current()
    }

    private func syncOverlayRegistry() {
        let ids = Set(windowNumbers.map { CGWindowID($0) })
        HandsOverlayRegistry.shared.set(ids)
    }

    var actions = HandsPillActions()
    /// Where the bar is now (top-left global points), for the takeover gate.
    var onFrame: (CGRect?) -> Void = { _ in }
    private let defaults: UserDefaults
    private var pill: HandsPanel?
    private var pillView: HandsHostingView<HandsBarView>?
    private var brackets: HandsPanel?
    private var halo: HandsPanel?
    private var trailPanel: HandsPanel?
    private var trailHideWork: DispatchWorkItem?
    private var escapeMonitor: Any?
    private var dragOrigin: NSPoint?
    private var dragMouseStart: NSPoint?
    private var rippleCount = 0
    private var fading = false
    private(set) var snapshot = HandsSessionSnapshot()
    private(set) var anchor: HandsPillPlacement.Anchor
    private(set) var preferredAnchor: HandsPillPlacement.Anchor
    /// Count of explicit re-front calls on the pill panel (for visibility regression tests).
    private(set) var orderFrontCount = 0
    private var keepOut = [CGRect]()
    private var keepOutStep: String?
    /// Where the bar is going (Cocoa points): the gate uses it at once, not halfway through the glide.
    private var placed: CGRect?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = HandsAttentionPrefs.savedAnchor(in: defaults)
        self.anchor = saved
        self.preferredAnchor = saved
    }

    /// For `CaptureController.excludedWindowNumbers`: always listed, since newer macOS versions no longer
    /// honour `sharingType` for every capture path.
    var windowNumbers: [Int] {
        [pill, brackets, halo, trailPanel].compactMap { $0?.windowNumber }.filter { $0 > 0 }
    }

    var pillFrame: CGRect? {
        guard let pill, pill.isVisible, !fading, let placed else { return nil }
        return HandsHUD.topLeft(placed)
    }

    static func primaryScreenHeight(in frames: [CGRect]) -> CGFloat {
        frames.first(where: { $0.origin == .zero })?.height ?? frames.first?.height ?? 0
    }

    static func topLeft(_ frame: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }

    static func topLeft(_ frame: CGRect) -> CGRect {
        topLeft(frame, primaryHeight: primaryScreenHeight(in: NSScreen.screens.map(\.frame)))
    }

    static func cocoa(_ frame: CGRect, primaryHeight: CGFloat) -> CGRect {
        topLeft(frame, primaryHeight: primaryHeight)
    }

    private static func panel(clickThrough: Bool, level: NSWindow.Level = HandsHUD.pillLevel) -> HandsPanel {
        let panel = HandsPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.configureAsOverlay(level: level, sharing: .none, ignoresMouse: clickThrough)
        // On every Space and over full-screen apps, never in Mission Control's window cycle, never moved by it.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        return panel
    }

    private func wiredActions() -> HandsPillActions {
        var wired = actions
        wired.editingNote = { [weak self] editing in
            self?.setEditingNote(editing)
        }
        wired.dragChanged = { [weak self] in
            self?.handleDragChanged()
        }
        wired.dragEnded = { [weak self] in
            self?.handleDragEnded()
        }
        return wired
    }

    func setEditingNote(_ editing: Bool) {
        guard let pill else { return }
        if editing {
            pill.allowsKey = true
            if !pill.isKeyWindow { pill.makeKey() }
        } else {
            if pill.allowsKey { pill.allowsKey = false }
            if pill.isKeyWindow { pill.resignKey() }
        }
    }

    private func handleDragChanged() {
        guard let pill else { return }
        let mouse = NSEvent.mouseLocation
        if dragMouseStart == nil {
            dragMouseStart = mouse
            dragOrigin = pill.frame.origin
        }
        guard let startMouse = dragMouseStart, let startOrigin = dragOrigin else { return }
        let nextOrigin = NSPoint(x: startOrigin.x + (mouse.x - startMouse.x), y: startOrigin.y + (mouse.y - startMouse.y))
        pill.setFrameOrigin(nextOrigin)
        placed = pill.frame
        onFrame(pillFrame)
    }

    private func handleDragEnded() {
        defer {
            dragMouseStart = nil
            dragOrigin = nil
        }
        guard let pill, let screen = screen() else { return }
        let visible = Self.topLeft(screen.visibleFrame)
        let currentTopLeft = Self.topLeft(pill.frame)
        let center = CGPoint(x: currentTopLeft.midX, y: currentTopLeft.midY)
        let snapped = HandsPillPlacement.nearestAnchor(for: center, screen: visible)
        setPreferredAnchor(snapped)
    }

    /// Updates and persists the user's preferred screen edge/corner anchor and repositions the bar.
    func setPreferredAnchor(_ next: HandsPillPlacement.Anchor) {
        guard !next.isDot else { return }
        preferredAnchor = next
        anchor = next
        HandsAttentionPrefs.saveAnchor(next, in: defaults)
        if snapshot.state != .off { place() }
    }

    func render(_ snapshot: HandsSessionSnapshot) {
        let ripple = snapshot.acting?.ripple == true && (self.snapshot.acting?.ripple != true || self.snapshot.acting?.target != snapshot.acting?.target)
        let fresh = self.snapshot.state == .off
        self.snapshot = snapshot
        guard snapshot.state != .off else { return fadeOut() }
        if fresh { anchor = preferredAnchor }
        if snapshot.state != .paused && snapshot.state != .asking {
            setEditingNote(false)
        }
        updateEscapeMonitor(active: snapshot.drawerOpen)
        // A dodge holds for the step it was made for.
        if !keepOut.isEmpty, snapshot.state != .acting || snapshot.acting?.step != keepOutStep {
            keepOut = []
            keepOutStep = nil
        }
        place()
        updateHalo()
        let target = snapshot.acting?.target ?? snapshot.asking?.target
        if let target, snapshot.state == .acting || snapshot.state == .asking {
            if ripple { rippleCount += 1 }
            let brackets = self.brackets ?? Self.panel(clickThrough: true)
            self.brackets = brackets
            syncOverlayRegistry()
            brackets.contentView = NSHostingView(rootView: HandsBracketsView(ripple: rippleCount))
            brackets.setFrame(target.insetBy(dx: -6, dy: -6), display: true)
            brackets.orderFrontRegardless()
        } else {
            brackets?.orderOut(nil)
        }
        syncOverlayRegistry()
    }

    private func updateHalo() {
        guard snapshot.showsHalo, let active = snapshot.activeWindow, active.frame.width > 8, active.frame.height > 8 else {
            halo?.orderOut(nil)
            return
        }
        let halo = self.halo ?? Self.panel(clickThrough: true, level: .floating)
        self.halo = halo
        syncOverlayRegistry()
        if halo.contentView == nil {
            halo.contentView = NSHostingView(rootView: HandsHaloView())
        }
        let frame = active.frame.insetBy(dx: -5, dy: -5)
        if halo.frame != frame { halo.setFrame(frame, display: true) }
        if !halo.isVisible { halo.orderFrontRegardless() }
    }

    func showTrail(_ trail: HandsActionTrail) {
        guard snapshot.state != .off else { return }
        let points: [CGPoint]
        switch trail.kind {
        case .click(let pt): points = [pt]
        case .drag(let pts): points = pts
        case .step(let pt): points = [pt]
        }
        guard !points.isEmpty else { return }
        var box = points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        box = box.insetBy(dx: -120, dy: -60)
        guard box.width > 1, box.height > 1 else { return }
        let panel = self.trailPanel ?? Self.panel(clickThrough: true, level: .statusBar)
        self.trailPanel = panel
        syncOverlayRegistry()
        panel.contentView = NSHostingView(rootView: HandsTrailView(trail: trail, box: box))
        panel.setFrame(box, display: true)
        panel.orderFrontRegardless()
        trailHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.trailPanel?.orderOut(nil)
            }
        }
        trailHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.72, execute: work)
    }

    private func updateEscapeMonitor(active: Bool) {
        if active && escapeMonitor == nil {
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.keyCode == 53, let self, self.snapshot.drawerOpen else { return event }
                self.actions.closeDrawer()
                return nil
            }
        } else if !active, let monitor = escapeMonitor {
            NSEvent.removeMonitor(monitor)
            escapeMonitor = nil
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
        syncOverlayRegistry()
        let wired = wiredActions()
        let view: HandsHostingView<HandsBarView>
        if let existing = pillView { view = existing } else {
            view = HandsHostingView(rootView: HandsBarView(snapshot: snapshot, actions: wired))
            pillView = view
            pill.contentView = view
        }
        guard let screen = screen() else { return }
        let available = screen.visibleFrame.width - 2 * HandsPillPlacement.margin
        view.rootView = HandsBarView(snapshot: snapshot, actions: wired, availableWidth: available)
        let full = view.fittingSize
        let visible = Self.topLeft(screen.visibleFrame)
        let mustShowFull = snapshot.state == .paused || snapshot.state == .asking
        let activeKeepOut = mustShowFull ? [] : keepOut
        let startingAnchor = mustShowFull && anchor.isDot ? preferredAnchor : anchor
        let chosen = HandsPillPlacement.choose(
            screen: visible,
            size: full,
            keepOut: activeKeepOut,
            current: startingAnchor,
            preferred: preferredAnchor
        )
        anchor = mustShowFull && chosen.isDot ? (preferredAnchor.isDot ? .topCenter : preferredAnchor) : chosen
        var size = full
        if anchor.isDot && !mustShowFull {
            view.rootView = HandsBarView(snapshot: snapshot, actions: wired, dot: true)
            size = view.fittingSize
        }
        let frame = Self.cocoa(HandsPillPlacement.frame(anchor, screen: visible, size: size))
        let moving = pill.isVisible && !fading && placed != nil && placed != frame
        placed = frame
        fading = false
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let crossFading = moving && reduceMotion && !mustShowFull
        if moving {
            if crossFading {
                // A cross-fade instead of a glide.
                pill.alphaValue = 0
                pill.setFrame(frame, display: true)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.glide
                    pill.animator().alphaValue = 1
                }
            } else if reduceMotion {
                pill.setFrame(frame, display: true)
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
        // Always cancel any pending fade and re-front so paused, asking, and acting states
        // reliably return onto the active Space and above full-screen windows.
        if !crossFading {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                pill.animator().alphaValue = 1
            }
            pill.alphaValue = 1
        }
        pill.orderFrontRegardless()
        orderFrontCount += 1
        onFrame(pillFrame)
    }

    private static func cocoa(_ frame: CGRect) -> CGRect { topLeft(frame) }

    /// Pure display selector used by `screen()` and multi-monitor regression tests.
    /// While paused or asking (with no active keep-out), prefers the display under the pointer
    /// (or the main screen) rather than sticking to a previous window or placement on another monitor.
    static func selectScreenIndex(
        state: HandsSessionState,
        keepOut: [CGRect],
        cocoaTargets: [CGRect],
        placed: CGRect?,
        mouseLocation: CGPoint,
        screenFrames: [CGRect],
        mainScreenIndex: Int?
    ) -> Int? {
        guard !screenFrames.isEmpty else { return nil }
        let primaryHeight = primaryScreenHeight(in: screenFrames)
        let points = keepOut.map { CGPoint(x: $0.midX, y: $0.midY) }
        if let first = points.first,
           let index = screenFrames.firstIndex(where: { topLeft($0, primaryHeight: primaryHeight).contains(first) }) {
            return index
        }
        if (state == .paused || state == .asking) && keepOut.isEmpty {
            if let index = screenFrames.firstIndex(where: { $0.contains(mouseLocation) }) {
                return index
            }
            if let index = screenFrames.firstIndex(where: { $0.insetBy(dx: -1, dy: -1).contains(mouseLocation) }) {
                return index
            }
            if let mainScreenIndex, screenFrames.indices.contains(mainScreenIndex) {
                return mainScreenIndex
            }
        }
        if let target = cocoaTargets.first,
           let index = screenFrames.firstIndex(where: { $0.intersects(target) }) {
            return index
        }
        if let placed,
           let index = screenFrames.firstIndex(where: { $0.intersects(placed) }) {
            return index
        }
        if let mainScreenIndex, screenFrames.indices.contains(mainScreenIndex) {
            return mainScreenIndex
        }
        return 0
    }

    private func screen() -> NSScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        let cocoaTargets = [snapshot.acting?.target, snapshot.asking?.target, snapshot.activeWindow?.frame].compactMap { $0 }
        let mainIndex = NSScreen.main.flatMap { main in screens.firstIndex(where: { $0 === main }) }
        guard let index = Self.selectScreenIndex(
            state: snapshot.state,
            keepOut: keepOut,
            cocoaTargets: cocoaTargets,
            placed: placed,
            mouseLocation: NSEvent.mouseLocation,
            screenFrames: screens.map(\.frame),
            mainScreenIndex: mainIndex
        ) else {
            return nil
        }
        return screens[index]
    }

    private func fadeOut() {
        setEditingNote(false)
        updateEscapeMonitor(active: false)
        brackets?.orderOut(nil)
        halo?.orderOut(nil)
        trailHideWork?.cancel()
        trailPanel?.orderOut(nil)
        keepOut = []
        syncOverlayRegistry()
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
        setEditingNote(false)
        updateEscapeMonitor(active: false)
        trailHideWork?.cancel()
        snapshot = HandsSessionSnapshot()
        pill?.orderOut(nil)
        brackets?.orderOut(nil)
        halo?.orderOut(nil)
        trailPanel?.orderOut(nil)
        HandsOverlayRegistry.shared.clear()
        onFrame(nil)
    }
}
