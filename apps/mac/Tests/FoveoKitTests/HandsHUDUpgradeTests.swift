import AppKit
import SwiftUI
import Testing
@testable import FoveoKit

/// Covers all 6 Live HUD upgrades on Mac: unified frosted coral accent, active-window halo & capture exclusion,
/// Dynamic-Island drawer, inline Pause/Skip `user_note` plumbing & redaction, drag-to-place persistence + auto-dodge,
/// and opt-in gentle ping + menu-bar pulse.
@Suite struct HandsHUDUpgradeTests {

    // MARK: 1. Single Foveo coral accent (no clashing hardcoded teal/orange)

    @Test func handsHUDHasNoHardcodedTealOrOrange() throws {
        let hudFile = DevApp.root.appendingPathComponent("Sources/FoveoKit/Hands/HandsHUD.swift")
        let source = try String(contentsOf: hudFile, encoding: .utf8)
        #expect(!source.contains("Color.teal"), "HandsHUD.swift should use FoveoTheme.accent instead of Color.teal")
        #expect(!source.contains("Color.orange"), "HandsHUD.swift should use FoveoTheme.accent instead of Color.orange")
        #expect(!source.contains(".foregroundStyle(.orange)"), "HandsHUD.swift should use FoveoTheme.accent instead of .orange")
        #expect(source.contains("NSVisualEffectView"), "HandsHUD.swift should use native macOS NSVisualEffectView vibrancy")
        #expect(source.contains("FoveoTheme.accent"), "HandsHUD.swift should use FoveoTheme.accent coral")
    }

    // MARK: 2. Active-window coral halo state & ScreenCaptureKit exclusion

    @Test func haloShowsOnlyWhileDrivingAndExcludesOverlaysFromCaptures() {
        var machine = HandsSessionMachine()
        let win = HandsActiveWindow(windowID: 42, pid: 100, app: "Notes", title: "Draft", frame: CGRect(x: 100, y: 100, width: 700, height: 500))
        machine.apply(.touch(agent: "Claude Code"), now: 1)
        machine.apply(.activeWindow(win), now: 1)
        #expect(!machine.snapshot.showsHalo)

        machine.apply(.acting(HandsActing(intent: "Edit draft", step: "Typing", progress: "1/2"), agent: nil), now: 2)
        #expect(machine.snapshot.showsHalo)

        machine.apply(.asking(HandsAsking(intent: "Edit draft", what: "send", why: "Asks first", deadline: Date().addingTimeInterval(60))), now: 3)
        #expect(machine.snapshot.showsHalo)

        // Paused hides halo while keeping activeWindow for "Jump to window"
        machine.apply(.paused(byYou: true), now: 4)
        #expect(!machine.snapshot.showsHalo)
        #expect(machine.snapshot.activeWindow == win)

        // Ending clears activeWindow and hides halo
        machine.apply(.end(by: .person), now: 5)
        #expect(!machine.snapshot.showsHalo)
        #expect(machine.snapshot.activeWindow == nil)

        // ScreenCaptureKit filter helper strictly strips all overlay window IDs (pill, brackets, halo, trail)
        let wanted: Set<CGWindowID> = [42, 99, 100, 101]
        let overlays: Set<CGWindowID> = [99, 100, 101, 200]
        #expect(HandsShot.excludingOverlayWindows(wanted, excluded: overlays) == [42])
    }

    // MARK: 3. Dynamic-Island live drawer (last 6 steps, toggle without interrupting run)

    @MainActor @Test func drawerRecordsLastSixStepsAndExpandsCleanly() {
        var machine = HandsSessionMachine()
        machine.apply(.touch(agent: "Claude Code"), now: 0)
        machine.apply(.acting(HandsActing(intent: "Fill form", step: "Step 1", progress: "1/8"), agent: nil), now: 1)
        for i in 1...8 {
            machine.apply(.stepLog(HandsStepLogItem(index: i, description: "Action \(i)", status: .running)), now: TimeInterval(i))
            machine.apply(.stepLog(HandsStepLogItem(index: i, description: "Action \(i)", status: .ok, durationMs: i * 25)), now: TimeInterval(i) + 0.1)
        }
        // In-place update keeps count capped at 6 (steps 3...8)
        #expect(machine.snapshot.recentSteps.count == 6)
        #expect(machine.snapshot.recentSteps.first?.index == 3)
        #expect(machine.snapshot.recentSteps.last?.index == 8)
        #expect(machine.snapshot.recentSteps.last?.durationMs == 200)

        // Toggling drawer open and closed never interrupts .acting
        #expect(!machine.snapshot.drawerOpen)
        machine.apply(.toggleDrawer, now: 9)
        #expect(machine.snapshot.drawerOpen && machine.state == .acting)

        let collapsedSize = NSHostingView(rootView: HandsBarView(snapshot: {
            var s = machine.snapshot; s.drawerOpen = false; return s
        }())).fittingSize
        let expandedSize = NSHostingView(rootView: HandsBarView(snapshot: machine.snapshot)).fittingSize
        #expect(collapsedSize.height == 70)
        #expect(expandedSize.height > collapsedSize.height + 60)

        machine.apply(.setDrawer(false), now: 10)
        #expect(!machine.snapshot.drawerOpen && machine.state == .acting)
    }

    // MARK: 4. Inline steer note (`user_note`) sanitization, Mailbox, and audit-log redaction

    @Test func userNoteIsSanitizedCappedAndRedactedInLogs() throws {
        // Strips controls, bidi overrides, collapses whitespace, caps to 300 chars
        let dirty = "  Use\u{0007}\u{202E} staging\n\taccount  instead  "
        #expect(HandsRules.sanitizeUserNote(dirty) == "Use staging account instead")
        #expect(HandsRules.sanitizeUserNote("   \n\t  ") == nil)
        let long = String(repeating: "a", count: 450)
        #expect(HandsRules.sanitizeUserNote(long)?.count == 300)

        // Redaction replaces user_note with user_note_length in audit logs and SSE
        let redacted = HandsRules.redact(["kind": "plan.paused", "user_note": "secret canary note"]) as? JSONObject
        #expect(redacted?["user_note"] == nil)
        #expect(redacted?["user_note_length"] as? Int == "secret canary note".utf16.count)

        // Schema accepts user_note on StepResult, RunResult, and ExecutorEvent
        let step = try HandsValidator.object("StepResult", ["i": 1, "status": "not_run", "reason": "skipped_by_user", "user_note": "Skip send"] as JSONObject)
        #expect(step.string("user_note") == "Skip send")
        let run = try HandsValidator.object("RunResult", ["status": "stopped_by_user", "steps": [step], "user_note": "Use staging"] as JSONObject)
        #expect(run.string("user_note") == "Use staging")
        let evt = try HandsValidator.object("ExecutorEvent", ["kind": "plan.paused", "plan_id": "p_1", "user_note": "Hold on"] as JSONObject)
        #expect(evt.string("user_note") == "Hold on")

        // Mailbox preserves sanitized note with Skip answer
        let mailbox = HandsMacExecutor.Mailbox()
        let qid = mailbox.beginAsk()
        mailbox.answer("skip", question: qid, note: "  Try button B\ninstead ")
        let gate = HandsGate()
        gate.begin()
        #expect(mailbox.waitAnswer(until: Date().addingTimeInterval(2), gate: gate) == "skip")
        #expect(mailbox.takeAnswerNote() == "Try button B instead")
        #expect(mailbox.takeAnswerNote() == nil)
    }

    // MARK: 5. Drag-to-place anchor snapping, persistence, and auto-dodge preservation

    @Test func dragToPlaceSnapsPersistsAndStillAutoDodges() {
        let screen = CGRect(x: 0, y: 25, width: 1440, height: 875)
        let size = CGSize(width: 490, height: 70)

        #expect(HandsPillPlacement.nearestAnchor(for: CGPoint(x: 120, y: 80), screen: screen) == .topLeft)
        #expect(HandsPillPlacement.nearestAnchor(for: CGPoint(x: 720, y: 80), screen: screen) == .topCenter)
        #expect(HandsPillPlacement.nearestAnchor(for: CGPoint(x: 1320, y: 80), screen: screen) == .topRight)
        #expect(HandsPillPlacement.nearestAnchor(for: CGPoint(x: 120, y: 840), screen: screen) == .bottomLeft)
        #expect(HandsPillPlacement.nearestAnchor(for: CGPoint(x: 720, y: 840), screen: screen) == .bottomCenter)
        #expect(HandsPillPlacement.nearestAnchor(for: CGPoint(x: 1320, y: 840), screen: screen) == .bottomRight)

        // Persists across sessions in UserDefaults
        let suite = "foveo.test.hud.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(HandsAttentionPrefs.savedAnchor(in: defaults) == .topCenter)
        HandsAttentionPrefs.saveAnchor(.bottomRight, in: defaults)
        #expect(HandsAttentionPrefs.savedAnchor(in: defaults) == .bottomRight)

        // Prefers saved anchor when clear, dodges when keepOut covers it, returns once clear
        #expect(HandsPillPlacement.choose(screen: screen, size: size, keepOut: [], current: .topCenter, preferred: .bottomRight) == .bottomRight)
        let bottomRightBlocked = [CGRect(x: 900, y: 800, width: 540, height: 100)]
        let dodged = HandsPillPlacement.choose(screen: screen, size: size, keepOut: bottomRightBlocked, current: .bottomRight, preferred: .bottomRight)
        #expect(dodged != .bottomRight)
        let dodgedFrame = HandsPillPlacement.frame(dodged, screen: screen, size: size)
        #expect(!bottomRightBlocked.contains { $0.intersects(dodgedFrame) })
        #expect(HandsPillPlacement.choose(screen: screen, size: size, keepOut: [], current: dodged, preferred: .bottomRight) == .bottomRight)
    }

    // MARK: 6. Opt-in gentle ping (default OFF) & menu-bar pulse

    @MainActor @Test func attentionPingDefaultsOffAndPulsesWhenInAnotherApp() {
        let suite = "foveo.test.ping.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        // Default OFF for zero surprise
        #expect(!HandsAttentionPrefs.shouldPlaySound(in: defaults))

        var asking = HandsSessionSnapshot()
        asking.state = .asking
        var pulses = 0, sounds = 0

        // Focused in Foveo: no pulse, no sound
        HandsAttentionNotifier.notify(for: asking, inOtherApp: false, defaults: defaults, postPulse: { pulses += 1 }, playSound: { sounds += 1 })
        #expect(pulses == 0 && sounds == 0)

        // Focused in another app with default OFF: pulses menu bar, no sound
        HandsAttentionNotifier.notify(for: asking, inOtherApp: true, defaults: defaults, postPulse: { pulses += 1 }, playSound: { sounds += 1 })
        #expect(pulses == 1 && sounds == 0)

        // Opt-in ON: pulses menu bar AND plays gentle sound on Asking and Your Turn (handback)
        HandsAttentionPrefs.setPlaySound(true, in: defaults)
        #expect(HandsAttentionPrefs.shouldPlaySound(in: defaults))
        HandsAttentionNotifier.notify(for: asking, inOtherApp: true, defaults: defaults, postPulse: { pulses += 1 }, playSound: { sounds += 1 })
        #expect(pulses == 2 && sounds == 1)

        var handback = HandsSessionSnapshot()
        handback.state = .paused
        handback.handback = true
        HandsAttentionNotifier.notify(for: handback, inOtherApp: true, defaults: defaults, postPulse: { pulses += 1 }, playSound: { sounds += 1 })
        #expect(pulses == 3 && sounds == 2)

        // Session triggers onAttention on Asking and Handback, never on acting or ordinary pause
        let session = HandsSession()
        var attentionStates = [HandsSessionState]()
        session.onAttention = { attentionStates.append($0.state) }
        session.report(.acting(HandsActing(intent: "Work", step: "Step 1"), agent: nil))
        session.report(.paused(byYou: true))
        #expect(attentionStates.isEmpty)
        session.report(.asking(HandsAsking(intent: "Work", what: "send", why: "Asks", deadline: Date().addingTimeInterval(60))))
        #expect(attentionStates == [.asking])
        session.report(.planEnded(status: "stopped", text: "Password", handback: true))
        #expect(attentionStates == [.asking, .paused])
    }
}
