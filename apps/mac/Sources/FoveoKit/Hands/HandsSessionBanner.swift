import SwiftUI

/// Actions exposed by the fallback Hands session banners in the Menu Bar popover and Studio -> Hands.
struct HandsSessionControlActions {
    var pause: @MainActor () -> Void = {}
    var resume: @MainActor () -> Void = {}
    var stop: @MainActor () -> Void = {}
    var end: @MainActor () -> Void = {}
    var holdNewPlans: @MainActor (Bool) -> Void = { _ in }

    @MainActor
    static var live: Self {
        Self(
            pause: { HandsService.shared.executor.pausePressed() },
            resume: { HandsService.shared.executor.resumePressed() },
            stop: { HandsService.shared.executor.stopPressed() },
            end: { HandsService.shared.executor.endPressed() },
            holdNewPlans: { HandsService.shared.executor.holdNewPlans($0) }
        )
    }
}

/// Compact live Hands session banner for the Menu Bar popover and Studio -> Hands.
/// Renders nothing while Hands is `.off` or `.ended` so idle surfaces stay uncluttered.
struct HandsSessionBanner: View {
    let snapshot: HandsSessionSnapshot
    var compact = false
    var actions: HandsSessionControlActions? = nil
    /// Optional hook run after Resume (e.g. closing the menu bar popover so Hands can act unimpeded).
    var onResume: (() -> Void)? = nil

    private var resolvedActions: HandsSessionControlActions { actions ?? .live }

    static func isVisible(for state: HandsSessionState) -> Bool {
        state != .off && state != .ended
    }

    static func headline(for snapshot: HandsSessionSnapshot) -> String {
        switch snapshot.state {
        case .paused:
            if snapshot.handback {
                if let app = snapshot.secureInputApp, !app.isEmpty {
                    return "Password box active in \(app)"
                }
                return "Hands paused · Your turn"
            }
            return snapshot.pausedByYou ? "Hands paused · You have control" : "Hands paused by agent"
        case .asking:
            return snapshot.title.isEmpty ? "Hands waiting for approval" : snapshot.title
        case .acting:
            return "Hands active · \(snapshot.title)"
        case .looking:
            return "Hands active · \(snapshot.title)"
        case .thinking, .idle:
            return snapshot.holdNewPlans ? "Hands · New plans paused" : "Hands active · \(snapshot.agent)"
        case .off, .ended:
            return ""
        }
    }

    static func detail(for snapshot: HandsSessionSnapshot, compact: Bool = false) -> String? {
        switch snapshot.state {
        case .paused:
            let base: String
            if let text = snapshot.detail, !text.isEmpty {
                base = text
            } else {
                base = "Resume to let \(snapshot.agent) continue, or end the session."
            }
            if !compact, !snapshot.handback, let app = snapshot.activeWindow?.app, !app.isEmpty {
                return "\(base) Bring \(app) frontmost before resuming foreground steps."
            }
            return base
        case .asking:
            if let why = snapshot.asking?.why, !why.isEmpty { return why }
            return "Review in the Hands bar, or stop below."
        case .acting:
            if let intent = snapshot.acting?.intent, !intent.isEmpty { return intent }
            return snapshot.detail
        case .looking, .thinking, .idle:
            return snapshot.detail
        case .off, .ended:
            return nil
        }
    }

    static func buttonTitles(for snapshot: HandsSessionSnapshot) -> [String] {
        switch snapshot.state {
        case .paused:
            return ["Resume", "End Session"]
        case .acting:
            return ["Pause", "Stop", "End Session"]
        case .asking:
            return ["Stop", "End Session"]
        case .looking, .thinking, .idle:
            return snapshot.holdNewPlans ? ["Resume", "End Session"] : ["Pause", "End Session"]
        case .off, .ended:
            return []
        }
    }

    private var needsAttention: Bool {
        snapshot.state == .paused || snapshot.state == .asking
    }

    var body: some View {
        if Self.isVisible(for: snapshot.state) {
            let corner: CGFloat = compact ? 10 : 12
            let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
            Group {
                if compact {
                    VStack(alignment: .leading, spacing: 8) {
                        statusHeader
                        actionButtons
                    }
                } else {
                    HStack(alignment: .center, spacing: 12) {
                        statusHeader
                        Spacer(minLength: 8)
                        actionButtons
                    }
                }
            }
            .padding(compact ? 10 : 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(needsAttention ? FoveoTheme.accentSoft : (compact ? MacChrome.fill : MacChrome.group), in: shape)
            .overlay(
                shape.strokeBorder(
                    needsAttention ? FoveoTheme.accent.opacity(0.38) : MacChrome.line2,
                    lineWidth: needsAttention ? 0.75 : 0.5
                )
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Foveo Hands session")
        }
    }

    private var statusHeader: some View {
        HStack(alignment: .top, spacing: 8) {
            statusIcon
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.headline(for: snapshot))
                    .font(.system(size: compact ? 12 : 13, weight: .semibold))
                    .foregroundStyle(FoveoTheme.ink)
                    .lineLimit(compact ? 2 : 1)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = Self.detail(for: snapshot, compact: compact), !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: compact ? 11 : 11.5))
                        .foregroundStyle(FoveoTheme.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch snapshot.state {
        case .paused:
            Image(systemName: snapshot.handback ? "hand.raised.fill" : "pause.circle.fill")
                .font(.system(size: compact ? 14 : 16, weight: .semibold))
                .foregroundStyle(FoveoTheme.accent)
                .frame(width: 18, height: 18)
        case .asking:
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: compact ? 14 : 16, weight: .semibold))
                .foregroundStyle(FoveoTheme.accent)
                .frame(width: 18, height: 18)
        case .acting:
            HandsPulseDot()
        case .looking, .thinking, .idle, .off, .ended:
            HandsStillDot()
        }
    }

    private var actionButtons: some View {
        let controls = resolvedActions
        return HStack(spacing: 6) {
            switch snapshot.state {
            case .paused:
                primaryButton("Resume") {
                    onResume?()
                    controls.resume()
                }
                secondaryButton("End Session", action: controls.end)
            case .acting:
                secondaryButton("Pause", action: controls.pause)
                secondaryButton("Stop", action: controls.stop)
                secondaryButton("End Session", action: controls.end)
            case .asking:
                secondaryButton("Stop", action: controls.stop)
                secondaryButton("End Session", action: controls.end)
            case .looking, .thinking, .idle:
                if snapshot.holdNewPlans {
                    primaryButton("Resume") {
                        onResume?()
                        controls.resume()
                    }
                } else {
                    secondaryButton("Pause") {
                        controls.holdNewPlans(true)
                    }
                }
                secondaryButton("End Session", action: controls.end)
            case .off, .ended:
                EmptyView()
            }
            if compact {
                Spacer(minLength: 0)
            }
        }
    }

    private func primaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: compact ? 11.5 : 12, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, compact ? 10 : 12)
                .frame(height: compact ? 25 : 27)
        }
        .buttonStyle(CoralButton(radius: 7))
        .fixedSize()
        .accessibilityLabel(title)
    }

    private func secondaryButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: compact ? 11.5 : 12, weight: .medium))
                .foregroundStyle(FoveoTheme.ink)
                .lineLimit(1)
                .padding(.horizontal, compact ? 9 : 11)
                .frame(height: compact ? 25 : 27)
        }
        .buttonStyle(RaisedButton(radius: 7))
        .fixedSize()
        .accessibilityLabel(title)
    }
}
