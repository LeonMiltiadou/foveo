import AppKit
import CoreGraphics
import SwiftUI
import Testing
@testable import FoveoKit

/// Regression suite for the three live pause-flow fixes:
/// 1. HUD pill visibility on pause/ask, non-dot guarantee, and multi-display/Space coordinate & screen selection.
/// 2. Reactive live Hands session controls in Menu Bar popover and Studio -> Hands (plus Dark/Light off-screen render proofs).
/// 3. Swift HandsHub returning `ok: false` for `paused_by_user` and `paused` while preserving 3-tier `done`/`unconfirmed` flags.
@MainActor
struct HandsPauseFlowTests {
    init() { Outside.makeInert() }

    // MARK: 1. HUD visibility, re-fronting, non-dot guarantee & multi-monitor display selection

    @Test func pausedAndAskingNeverCollapseToDot() {
        var paused = HandsSessionSnapshot()
        paused.state = .paused
        paused.pausedByYou = true
        paused.detail = "Resume when you are ready."

        var asking = HandsSessionSnapshot()
        asking.state = .asking
        asking.asking = HandsAsking(
            intent: "Send reply",
            what: "press \"Send\" in Mail",
            why: "Sending asks first.",
            deadline: Date().addingTimeInterval(120)
        )

        var idle = HandsSessionSnapshot()
        idle.state = .idle
        idle.expanded = false

        let dotIdleSize = NSHostingView(rootView: HandsBarView(snapshot: idle, dot: true)).fittingSize
        let pausedEvenWithDot = NSHostingView(rootView: HandsBarView(snapshot: paused, dot: true)).fittingSize
        let askingEvenWithDot = NSHostingView(rootView: HandsBarView(snapshot: asking, dot: true)).fittingSize

        // Idle dot is the 28pt circle + 14pt shadow padding on each side (56x56).
        #expect(dotIdleSize.width <= 64 && dotIdleSize.height <= 64)
        // Paused and Asking must NEVER collapse to the 28pt dot even if dot=true is passed.
        #expect(pausedEvenWithDot.width >= 260 && pausedEvenWithDot.height >= 76)
        #expect(askingEvenWithDot.width >= 260 && askingEvenWithDot.height >= 130)
    }

    @Test func hudPillLevelSitsAboveStatusWindow() {
        let statusRaw = Int(CGWindowLevelForKey(.statusWindow))
        let popupRaw = Int(CGWindowLevelForKey(.popUpMenuWindow))
        #expect(HandsHUD.pillLevel.rawValue == statusRaw + 1)
        #expect(HandsHUD.pillLevel.rawValue > NSWindow.Level.statusBar.rawValue)
        #expect(HandsHUD.pillLevel.rawValue < popupRaw)
    }

    @Test func multiMonitorCoordinateRoundTripAndPrimaryHeight() {
        // Primary display (1440x900 at origin 0,0) is intentionally NOT at index 0 to verify origin == .zero lookup.
        let right = CGRect(x: 1440, y: 0, width: 1920, height: 1080)
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let above = CGRect(x: 0, y: 900, width: 1920, height: 1080)
        let below = CGRect(x: 0, y: -1080, width: 1920, height: 1080)
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)

        let frames = [right, above, primary, below, left]
        let primaryHeight = HandsHUD.primaryScreenHeight(in: frames)
        #expect(primaryHeight == 900)

        // Verify top-left <-> Cocoa round-trip for every secondary monitor arrangement.
        for monitor in frames {
            let sample = CGRect(x: monitor.minX + 120, y: monitor.minY + 180, width: 490, height: 76)
            let topLeft = HandsHUD.topLeft(sample, primaryHeight: primaryHeight)
            let roundTripped = HandsHUD.cocoa(topLeft, primaryHeight: primaryHeight)
            #expect(roundTripped == sample)
        }

        // Above primary (Cocoa y in [900, 1980]) maps to negative top-left y in [-1080, 0].
        let aboveTL = HandsHUD.topLeft(above, primaryHeight: primaryHeight)
        #expect(aboveTL.minY == -1080 && aboveTL.maxY == 0)

        // Below primary (Cocoa y in [-1080, 0]) maps to top-left y in [900, 1980].
        let belowTL = HandsHUD.topLeft(below, primaryHeight: primaryHeight)
        #expect(belowTL.minY == 900 && belowTL.maxY == 1980)
    }

    @Test func pausedAndAskingPreferCursorDisplayOverOldPlacedOrActiveWindow() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let external = CGRect(x: 1440, y: 0, width: 2560, height: 1440)
        let screens = [primary, external]
        let oldWindowOnPrimary = CGRect(x: 100, y: 100, width: 800, height: 600)
        let oldPillOnPrimary = CGRect(x: 475, y: 800, width: 490, height: 70)
        let cursorOnExternal = CGPoint(x: 2100, y: 700)

        // When paused with no keepOut, pill follows the user's cursor onto the external monitor.
        let pausedIdx = HandsHUD.selectScreenIndex(
            state: .paused,
            keepOut: [],
            cocoaTargets: [oldWindowOnPrimary],
            placed: oldPillOnPrimary,
            mouseLocation: cursorOnExternal,
            screenFrames: screens,
            mainScreenIndex: 0
        )
        #expect(pausedIdx == 1)

        // Same for asking state.
        let askingIdx = HandsHUD.selectScreenIndex(
            state: .asking,
            keepOut: [],
            cocoaTargets: [oldWindowOnPrimary],
            placed: oldPillOnPrimary,
            mouseLocation: cursorOnExternal,
            screenFrames: screens,
            mainScreenIndex: 0
        )
        #expect(askingIdx == 1)

        // If cursor is outside all known frames, falls back to NSScreen.main before old activeWindow/placed.
        let fallbackMainIdx = HandsHUD.selectScreenIndex(
            state: .paused,
            keepOut: [],
            cocoaTargets: [oldWindowOnPrimary],
            placed: oldPillOnPrimary,
            mouseLocation: CGPoint(x: -9999, y: -9999),
            screenFrames: screens,
            mainScreenIndex: 1
        )
        #expect(fallbackMainIdx == 1)

        // While acting, still sticks to the target window's display even if the cursor is elsewhere.
        let actingIdx = HandsHUD.selectScreenIndex(
            state: .acting,
            keepOut: [],
            cocoaTargets: [oldWindowOnPrimary],
            placed: oldPillOnPrimary,
            mouseLocation: cursorOnExternal,
            screenFrames: screens,
            mainScreenIndex: 1
        )
        #expect(actingIdx == 0)
    }

    @Test(.enabled(if: VisibleScreenTests.enabled, VisibleScreenTests.reason))
    func hudReFrontsUnconditionallyOnPausedAskingAndActingTransitions() throws {
        let hud = HandsHUD()
        defer { hud.hideNow() }

        var acting = HandsSessionSnapshot()
        acting.state = .acting
        acting.acting = HandsActing(intent: "Fill form", step: "Typing", progress: "1/2")
        hud.render(acting)
        let afterActing = hud.orderFrontCount
        #expect(afterActing == 1)
        #expect(hud.pillFrame != nil)

        // Transitioning while pill is ALREADY visible must still re-front (never gated by !pill.isVisible).
        var paused = acting
        paused.state = .paused
        paused.acting = nil
        paused.pausedByYou = true
        hud.render(paused)
        #expect(hud.orderFrontCount == afterActing + 1)
        #expect(!hud.anchor.isDot)
        #expect(hud.pillFrame != nil)

        // Re-rendering paused or entering asking re-fronts again.
        var asking = paused
        asking.state = .asking
        asking.asking = HandsAsking(intent: "Send", what: "press Send", why: "Asks first", deadline: Date().addingTimeInterval(60))
        hud.render(asking)
        #expect(hud.orderFrontCount == afterActing + 2)
        #expect(!hud.anchor.isDot)
        let askingFrame = try #require(hud.pillFrame)

        // Dodging while asking still moves the full card to another clear anchor without collapsing to a dot.
        let dodgedFrame = try #require(hud.dodge([askingFrame]))
        #expect(dodgedFrame.origin != askingFrame.origin)
        #expect(!hud.anchor.isDot)

        // Even when keepOut covers the entire display, paused/asking never collapses to a 28px dot.
        let hugeKeepOut = [CGRect(x: -5000, y: -5000, width: 15000, height: 15000)]
        _ = hud.dodge(hugeKeepOut)
        #expect(!hud.anchor.isDot)
    }

    // MARK: 2. Menu Bar & Studio -> Hands fallback controls + Dark & Light off-screen proofs

    @Test func sessionBannerVisibilityHeadlinesAndButtons() {
        // Off and Ended show nothing extra (zero clutter when idle).
        #expect(!HandsSessionBanner.isVisible(for: .off))
        #expect(!HandsSessionBanner.isVisible(for: .ended))

        var paused = HandsSessionSnapshot()
        paused.state = .paused
        paused.pausedByYou = true
        #expect(HandsSessionBanner.isVisible(for: .paused))
        #expect(HandsSessionBanner.headline(for: paused) == "Hands paused · You have control")
        #expect(HandsSessionBanner.buttonTitles(for: paused) == ["Resume", "End Session"])

        // Studio banner reminds the user to bring the target app frontmost for foreground plans.
        var pausedWithActive = paused
        pausedWithActive.activeWindow = HandsActiveWindow(
            windowID: 9, pid: 100, app: "Notes", title: "Draft", frame: CGRect(x: 0, y: 0, width: 600, height: 400)
        )
        #expect(HandsSessionBanner.detail(for: pausedWithActive, compact: false)?.contains("Bring Notes frontmost") == true)
        #expect(HandsSessionBanner.detail(for: pausedWithActive, compact: true)?.contains("Bring Notes frontmost") == false)

        var securePaused = HandsSessionSnapshot()
        securePaused.state = .paused
        securePaused.handback = true
        securePaused.secureInputApp = "Safari"
        #expect(HandsSessionBanner.headline(for: securePaused) == "Password box active in Safari")
        #expect(HandsSessionBanner.buttonTitles(for: securePaused) == ["Resume", "End Session"])

        var acting = HandsSessionSnapshot()
        acting.state = .acting
        acting.acting = HandsActing(intent: "Fill form", step: "Clicking Save", progress: "2/4")
        #expect(HandsSessionBanner.isVisible(for: .acting))
        #expect(HandsSessionBanner.headline(for: acting).hasPrefix("Hands active · "))
        #expect(HandsSessionBanner.buttonTitles(for: acting) == ["Pause", "Stop", "End Session"])

        var asking = HandsSessionSnapshot()
        asking.state = .asking
        asking.asking = HandsAsking(intent: "Send", what: "press Send", why: "Asks first", deadline: Date().addingTimeInterval(60))
        #expect(HandsSessionBanner.buttonTitles(for: asking) == ["Stop", "End Session"])

        var thinking = HandsSessionSnapshot()
        thinking.state = .thinking
        thinking.agent = "Claude Code"
        #expect(HandsSessionBanner.headline(for: thinking) == "Hands active · Claude Code")
        #expect(HandsSessionBanner.buttonTitles(for: thinking) == ["Pause", "End Session"])
        thinking.holdNewPlans = true
        #expect(HandsSessionBanner.buttonTitles(for: thinking) == ["Resume", "End Session"])
    }

    @Test func reactiveSessionMirrorAndFallbackControlWiring() async throws {
        let executor = HandsMacExecutor(liveInput: false)
        let session = HandsSession()
        executor.session = session

        #expect(session.snapshot.state == .off)

        // Start a session, begin a plan, and pause it via the gate.
        session.report(.touch(agent: "claude-code"))
        #expect(session.snapshot.state == .thinking)
        #expect(session.snapshot.agent == "Claude Code")

        executor.gate.begin()
        executor.gate.pauseByYou(.pointer)
        session.report(.paused(byYou: true))
        #expect(session.snapshot.state == .paused)
        #expect(session.snapshot.pausedByYou == true)
        #expect(executor.gate.isPaused)

        // Wire fallback controls directly to executor (same wiring as HandsSessionControlActions.live).
        let controls = HandsSessionControlActions(
            pause: { executor.pausePressed() },
            resume: { executor.resumePressed() },
            stop: { executor.stopPressed() },
            end: { executor.endPressed() },
            holdNewPlans: { executor.holdNewPlans($0) }
        )

        // Resume releases the paused gate cleanly.
        controls.resume()
        #expect(executor.gate.isRunning)

        // Pause re-closes the gate.
        controls.pause()
        #expect(executor.gate.isPaused)

        // End Session stops the gate, which goes idle once the session has ended.
        controls.end()
        #expect(executor.gate.isStopped || executor.gate.current == .idle)
        for _ in 0..<40 where session.snapshot.state != .ended && session.snapshot.state != .off {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(session.snapshot.state == .ended || session.snapshot.state == .off)
    }

    @Test func menuBarAndStudioRenderPausedControlsCleanlyInDarkAndLight() async throws {
        let index = LibraryIndex()
        let activity = InboxActivity()
        activity.online = true
        activity.clients = ["Claude Code"]

        let idleSession = HandsSession()
        let pausedSession = HandsSession()
        pausedSession.report(.touch(agent: "claude-code"))
        pausedSession.report(.paused(byYou: true))

        // Idle MenuBarPanel keeps exact idle height; paused MenuBarPanel expands cleanly at the same fixed width.
        let idleMenu = NSHostingView(rootView: MenuBarPanel(
            index: index, store: ShotStore(), activity: activity, handsSession: idleSession, close: {}, send: { _ in }
        )).fittingSize
        let pausedMenu = NSHostingView(rootView: MenuBarPanel(
            index: index, store: ShotStore(), activity: activity, handsSession: pausedSession, close: {}, send: { _ in }
        )).fittingSize
        #expect(idleMenu.width == MenuBarPanel.width)
        #expect(pausedMenu.width == MenuBarPanel.width)
        #expect(pausedMenu.height > idleMenu.height + 40)

        let pausedSettingsModel = HandsSettingsModel(
            snapshot: HandsSettingsSnapshot(enabled: true, accessibility: true, chrome: true),
            session: pausedSession,
            actions: HandsSessionControlActions()
        )
        let proofDir = ProcessInfo.processInfo.environment["FOVEO_PAUSE_PROOFS"]
            ?? ProcessInfo.processInfo.environment["FOVEO_MAC_PROOFS"]

        // Render both paused surfaces off-screen in Dark and Light appearances and assert non-empty, distinct bitmaps.
        let menuDark = try await renderOffscreen(
            MenuBarPanel(
                index: index, store: ShotStore(), activity: activity, handsSession: pausedSession,
                handsActions: HandsSessionControlActions(), close: {}, send: { _ in }
            ),
            size: CGSize(width: MenuBarPanel.width, height: max(460, pausedMenu.height)),
            dark: true
        )
        let menuLight = try await renderOffscreen(
            MenuBarPanel(
                index: index, store: ShotStore(), activity: activity, handsSession: pausedSession,
                handsActions: HandsSessionControlActions(), close: {}, send: { _ in }
            ),
            size: CGSize(width: MenuBarPanel.width, height: max(460, pausedMenu.height)),
            dark: false
        )
        #expect(menuDark.count > 2000 && menuLight.count > 2000)
        #expect(menuDark != menuLight)

        let studioDark = try await renderOffscreen(
            HandsSettingsView(model: pausedSettingsModel).background(FoveoTheme.canvas),
            size: CGSize(width: 780, height: 520),
            dark: true
        )
        let studioLight = try await renderOffscreen(
            HandsSettingsView(model: pausedSettingsModel).background(FoveoTheme.canvas),
            size: CGSize(width: 780, height: 520),
            dark: false
        )
        #expect(studioDark.count > 2000 && studioLight.count > 2000)
        #expect(studioDark != studioLight)

        if let proofDir, !proofDir.isEmpty {
            let root = URL(fileURLWithPath: proofDir)
            for (folder, files) in [
                ("dark", [("menubar-hands-paused.png", menuDark), ("studio-hands-paused.png", studioDark)]),
                ("light", [("menubar-hands-paused.png", menuLight), ("studio-hands-paused.png", studioLight)]),
            ] {
                let dir = root.appendingPathComponent(folder)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                for (name, png) in files {
                    try png.write(to: dir.appendingPathComponent(name))
                }
            }
        }
    }

    private func renderOffscreen<V: View>(_ view: V, size: CGSize, dark: Bool) async throws -> Data {
        let host = NSHostingView(
            rootView: view
                .frame(width: size.width, height: size.height)
                .environment(\.displayScale, 2)
                .environment(\.controlActiveState, .key)
        )
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        defer { window.contentView = nil }
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.representation(using: .png, properties: [:]))
    }

    // MARK: 3. Swift HandsHub outcome flags (`paused_by_user` & `paused` -> `ok: false`)

    @Test func swiftHubReturnsOkFalseForPausedWhilePreservingThreeTierFlags() throws {
        // Paused by user with 0 steps run -> ok: false, verified: false, dispatched: false, needsCheck: false.
        let pausedZero = HandsHub.outcomeFlags(status: "paused_by_user", steps: [["i": 1, "status": "not_run"]])
        #expect(pausedZero.ok == false && pausedZero.verified == false && pausedZero.dispatched == false && pausedZero.needsCheck == false)

        // Agent-paused with 0 steps run -> ok: false, verified: false, dispatched: false, needsCheck: false.
        let agentPausedZero = HandsHub.outcomeFlags(status: "paused", steps: [["i": 1, "status": "not_run"]])
        #expect(agentPausedZero.ok == false && agentPausedZero.verified == false && agentPausedZero.dispatched == false && agentPausedZero.needsCheck == false)

        // Paused after step 1 completed cleanly -> ok: false, dispatched: true, needsCheck: false.
        let pausedMidConfirmed = HandsHub.outcomeFlags(status: "paused_by_user", steps: [
            ["i": 1, "status": "ok", "effect": "confirmed"],
            ["i": 2, "status": "not_run"],
        ])
        #expect(pausedMidConfirmed.ok == false && pausedMidConfirmed.verified == false && pausedMidConfirmed.dispatched == true && pausedMidConfirmed.needsCheck == false)

        // Paused after an unconfirmed/sent step -> ok: false, dispatched: true, needsCheck: true.
        let pausedMidUncertain = HandsHub.outcomeFlags(status: "paused_by_user", steps: [
            ["i": 1, "status": "ok", "effect": "sent"],
            ["i": 2, "status": "not_run"],
        ])
        #expect(pausedMidUncertain.ok == false && pausedMidUncertain.verified == false && pausedMidUncertain.dispatched == true && pausedMidUncertain.needsCheck == true)

        // Wave 3 3-tier flags stay intact: done, unconfirmed, previewed, plus active running/waiting.
        let done = HandsHub.outcomeFlags(status: "done", steps: [["i": 1, "status": "ok", "effect": "confirmed"]])
        #expect(done.ok == true && done.verified == true && done.dispatched == true && done.needsCheck == false)

        let unconfirmed = HandsHub.outcomeFlags(status: "unconfirmed", steps: [["i": 1, "status": "ok", "effect": "sent"]])
        #expect(unconfirmed.ok == true && unconfirmed.verified == false && unconfirmed.dispatched == true && unconfirmed.needsCheck == true)

        let previewed = HandsHub.outcomeFlags(status: "previewed", steps: [["i": 1, "status": "not_run"]])
        #expect(previewed.ok == true && previewed.verified == false && previewed.dispatched == false && previewed.needsCheck == false)

        let running = HandsHub.outcomeFlags(status: "running", steps: [["i": 1, "status": "not_run"]])
        #expect(running.ok == true)

        let waiting = HandsHub.outcomeFlags(status: "waiting", steps: [["i": 1, "status": "not_run"]])
        #expect(waiting.ok == true)

        // Generated tool descriptions document paused_by_user -> ok false and fallback controls.
        let data = try #require(HandsSchema.toolsJSON.data(using: .utf8))
        let tools = try #require(try JSONSerialization.jsonObject(with: data) as? [JSONObject])
        let runDesc = tools.first { $0.string("name") == "hands_run" }?.string("description") ?? ""
        let statusDesc = tools.first { $0.string("name") == "hands_status" }?.string("description") ?? ""
        #expect(runDesc.contains("paused_by_user") && runDesc.contains("ok false") && runDesc.contains("Foveo menu bar") && runDesc.contains("Studio -> Hands"))
        #expect(statusDesc.contains("paused_by_user") && statusDesc.contains("ok false") && statusDesc.contains("person_busy"))
    }
}
