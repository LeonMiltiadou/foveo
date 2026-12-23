import AppKit
import ApplicationServices
import CoreGraphics
import Testing
@testable import FoveoKit

/// Regression suite for blind Mac gauntlet findings:
/// 1. Deadlock-proof bounded `HandsAX.performAction` never stalls when an `AXPress` blocks in a modal alert/sheet.
/// 2. Semantic `drag` with passing `expect` upgrades `effect` to `confirmed` (`expect_matched`) and post-drag AX settle confirms delayed label/status changes.
/// 3. Windowless app multi-step plan (`open` -> `key Meta+n` -> `key Meta+l`) hands off `boundApp` cleanly and binds the new window without `no_window`.
@MainActor
struct HandsRun7RegressionTests {
    init() { Outside.makeInert() }

    // MARK: 1. Deadlock-proof bounded AXPress (NSSavePanel modal hang protection)

    @Test func testBoundedPerformActionNeverDeadlocksOnHungModalPress() {
        let releaseHungPress = DispatchSemaphore(value: 0)
        defer { releaseHungPress.signal() }

        let started = ProcessInfo.processInfo.systemUptime
        let hungResult = HandsAX.performActionBounded(
            timeout: 0.12,
            grace: 0.05,
            pollInterval: 0.015,
            abort: { false }
        ) {
            // Simulate macOS NSSavePanel's synchronous modal alert blocking AXUIElementPerformAction.
            _ = releaseHungPress.wait(timeout: .now() + 10)
            return .success
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - started

        #expect(hungResult.timedOut == true)
        #expect(hungResult.aborted == false)
        #expect(hungResult.error == .cannotComplete)
        #expect(hungResult.mayHaveActed == true)
        #expect(elapsed < 1.0, "Hung AXPress must unwind within bounded timeout + grace, took \(elapsed)s")

        // Subsequent executor AX action must remain immediately responsive while the earlier modal call is still parked.
        let followUpStart = ProcessInfo.processInfo.systemUptime
        let followUp = HandsAX.performActionBounded(timeout: 0.5, grace: 0.1, pollInterval: 0.01) {
            .success
        }
        let followUpElapsed = ProcessInfo.processInfo.systemUptime - followUpStart
        #expect(followUp.error == .success)
        #expect(followUp.timedOut == false)
        #expect(followUp.aborted == false)
        #expect(followUp.mayHaveActed == true)
        #expect(followUpElapsed < 0.3)

        // Aborting mid-hang (e.g. gate.isStopped) must return immediately with aborted == true.
        let stopFlag = HandsAtomic(0)
        let releaseAbortedPress = DispatchSemaphore(value: 0)
        defer { releaseAbortedPress.signal() }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.05) {
            stopFlag.value = 1
        }
        let abortStart = ProcessInfo.processInfo.systemUptime
        let aborted = HandsAX.performActionBounded(
            timeout: 1.5,
            grace: 0.25,
            pollInterval: 0.01,
            abort: { stopFlag.value != 0 }
        ) {
            _ = releaseAbortedPress.wait(timeout: .now() + 10)
            return .success
        }
        let abortElapsed = ProcessInfo.processInfo.systemUptime - abortStart
        #expect(aborted.aborted == true)
        #expect(aborted.timedOut == false)
        #expect(aborted.mayHaveActed == false)
        #expect(abortElapsed < 0.6, "Stopped plan must abort hung AXPress promptly, took \(abortElapsed)s")
    }

    // MARK: 2. Chess 3D drag confirmation race (expect upgrade + post-drag AX settle)

    @Test func testDragExpectUpgradeAndPostDragAXSettleConfirmation() {
        // Explicit `expect` transitioning from unsatisfied -> satisfied upgrades `sent` / `unverified` -> `confirmed`.
        #expect(HandsMacExecutor.shouldUpgradeEffectFromExpect(
            stepStatus: "ok",
            effect: "sent",
            verification: nil,
            stillUnverified: true,
            expectPreSatisfied: false,
            isRunning: true,
            pausesUnchanged: true,
            inputUnchanged: true
        ))
        #expect(HandsMacExecutor.shouldUpgradeEffectFromExpect(
            stepStatus: "ok",
            effect: "unverified",
            verification: "dispatch_only",
            stillUnverified: true,
            expectPreSatisfied: false,
            isRunning: true,
            pausesUnchanged: true,
            inputUnchanged: true
        ))

        // Already-true expectations, paused/stopped runs, or human input never falsely upgrade.
        #expect(!HandsMacExecutor.shouldUpgradeEffectFromExpect(
            stepStatus: "ok", effect: "sent", verification: nil,
            stillUnverified: true, expectPreSatisfied: true,
            isRunning: true, pausesUnchanged: true, inputUnchanged: true
        ))
        #expect(!HandsMacExecutor.shouldUpgradeEffectFromExpect(
            stepStatus: "ok", effect: "sent", verification: nil,
            stillUnverified: true, expectPreSatisfied: false,
            isRunning: false, pausesUnchanged: true, inputUnchanged: true
        ))
        #expect(!HandsMacExecutor.shouldUpgradeEffectFromExpect(
            stepStatus: "ok", effect: "sent", verification: nil,
            stillUnverified: true, expectPreSatisfied: false,
            isRunning: true, pausesUnchanged: false, inputUnchanged: true
        ))
        #expect(!HandsMacExecutor.shouldUpgradeEffectFromExpect(
            stepStatus: "ok", effect: "sent", verification: nil,
            stillUnverified: true, expectPreSatisfied: false,
            isRunning: true, pausesUnchanged: true, inputUnchanged: false
        ))

        // Follow-up wait/assert check confirmation covers pointer mutations including `drag`,
        // while unrelated window-rebind actions stay limited to key/menu/press.
        #expect(HandsMacExecutor.followUpCheckConfirmableVerbs.contains("drag"))
        #expect(HandsMacExecutor.followUpCheckConfirmableVerbs.contains("click_at"))
        #expect(HandsMacExecutor.followUpCheckConfirmableVerbs.contains("stroke"))
        #expect(!HandsMacExecutor.followUpActionConfirmableVerbs.contains("drag"))
        #expect(HandsMacExecutor.followUpActionConfirmableVerbs.contains("key"))

        // DragControlState detects renamed piece (`white pawn, e2` -> `white pawn, e4`), movement, and disappearance.
        let beforePawn = HandsObserved.DragControlState(
            readable: true,
            name: "white pawn, e2",
            frame: CGRect(x: 200, y: 400, width: 40, height: 40),
            value: nil,
            checked: nil
        )
        let afterMovedName = HandsObserved.DragControlState(
            readable: true,
            name: "white pawn, e4",
            frame: CGRect(x: 200, y: 400, width: 40, height: 40),
            value: nil,
            checked: nil
        )
        let afterMovedFrame = HandsObserved.DragControlState(
            readable: true,
            name: "white pawn, e2",
            frame: CGRect(x: 200, y: 310, width: 40, height: 40),
            value: nil,
            checked: nil
        )
        #expect(HandsObserved.dragControlEvidence(before: beforePawn, after: beforePawn, isGone: false) == nil)
        #expect(HandsObserved.dragControlEvidence(before: beforePawn, after: afterMovedName, isGone: false) == "display_changed")
        #expect(HandsObserved.dragControlEvidence(before: beforePawn, after: afterMovedFrame, isGone: false) == "display_changed")
        #expect(HandsObserved.dragControlEvidence(before: beforePawn, after: nil, isGone: true) == "element_gone")

        // Post-drag AX settle poll confirms delayed label change after animation settles.
        var polls = 0
        let settled = HandsMacExecutor.pollPostDragAXSettle(
            timeout: 0.5,
            interval: 0.01,
            running: { true },
            sleep: { _ in }
        ) {
            polls += 1
            return polls >= 3
                ? HandsObserved.dragControlEvidence(before: beforePawn, after: afterMovedName, isGone: false)
                : nil
        }
        #expect(settled == "display_changed")
        #expect(polls == 3)

        // Takeover / pause aborts post-drag AX settle immediately without waiting out the budget.
        var interruptedPolls = 0
        let interrupted = HandsMacExecutor.pollPostDragAXSettle(
            timeout: 1.5,
            interval: 0.01,
            running: { interruptedPolls < 1 },
            sleep: { _ in }
        ) {
            interruptedPolls += 1
            return nil
        }
        #expect(interrupted == nil)
        #expect(interruptedPolls == 1)
    }

    // MARK: 3. Windowless Chrome multi-step plan (`open` + `Meta+n` + `Meta+l`)

    @Test func testWindowlessChromeOpenPlusMetaNPlanBindsWithoutNoWindow() {
        let multiStepPlan: JSONObject = [
            "steps": [
                ["do": "open", "app": "Google Chrome"] as JSONObject,
                ["do": "key", "key": "Meta+n"] as JSONObject,
                ["do": "key", "key": "Meta+l"] as JSONObject,
            ],
        ]
        let steps = multiStepPlan["steps"] as? [JSONObject] ?? []

        // Plan starting with `open` starts unbound and recognizes step 2 (`Meta+n`) as a window-creating step.
        #expect(HandsMacExecutor.startsUnbound(multiStepPlan))
        #expect(HandsMacExecutor.nextStepCreatesWindow(steps: steps, after: 0))
        #expect(!HandsMacExecutor.nextStepCreatesWindow(steps: steps, after: 1))
        #expect(!HandsMacExecutor.nextStepCreatesWindow(steps: steps, after: 2))

        // Standalone `open` or `open` followed by `Meta+l` does NOT defer window creation.
        #expect(!HandsMacExecutor.nextStepCreatesWindow(steps: [steps[0]], after: 0))
        #expect(!HandsMacExecutor.nextStepCreatesWindow(steps: [steps[0], steps[2]], after: 0))

        // `open` followed by `menu File > New Window` hands off cleanly, while non-creating menus
        // such as `Format > Make Plain Text` do NOT defer window creation.
        let openPlusMenu: [JSONObject] = [
            ["do": "open", "app": "Google Chrome"],
            ["do": "menu", "path": ["File", "New Window"]],
        ]
        #expect(HandsMacExecutor.nextStepCreatesWindow(steps: openPlusMenu, after: 0))
        let openPlusNonCreatingMenu: [JSONObject] = [
            ["do": "open", "app": "TextEdit"],
            ["do": "menu", "path": ["Format", "Make Plain Text"]],
        ]
        #expect(!HandsMacExecutor.nextStepCreatesWindow(steps: openPlusNonCreatingMenu, after: 0))

        // When Chrome is running with no bound window (even if a tiny transient window was counted
        // in onScreenDocumentCount), `open` still binds `boundApp` cleanly so `Meta+n` never hits `no_window`.
        #expect(HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "ok",
            hasBoundWindow: false,
            hasRunningRegularApp: true,
            onScreenDocumentCount: 0
        ))
        #expect(HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "ok",
            hasBoundWindow: false,
            hasRunningRegularApp: true,
            onScreenDocumentCount: 1
        ))
        #expect(!HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "ok",
            hasBoundWindow: true,
            hasRunningRegularApp: true,
            onScreenDocumentCount: 0
        ))
        #expect(!HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "failed",
            hasBoundWindow: false,
            hasRunningRegularApp: true,
            onScreenDocumentCount: 0
        ))
        #expect(!HandsMacExecutor.shouldBindWindowlessApp(
            openStatus: "ok",
            hasBoundWindow: false,
            hasRunningRegularApp: false,
            onScreenDocumentCount: 0
        ))

        // With `boundApp` set, `Meta+n` is permitted without `no_window`, while `Meta+l` requires the bound window created by `Meta+n`.
        #expect(HandsMacExecutor.allowsWindowlessStep(steps[1], hasBoundApp: true))
        #expect(!HandsMacExecutor.allowsWindowlessStep(steps[2], hasBoundApp: true))

        // A freshly created Chrome `AXStandardWindow` whose tabs/webarea haven't mounted yet is a valid `.document`
        // fallback (never dropped as `.panel`), while real tabbed/page windows still rank ahead and dialogs stay `.panel`.
        let freshChromeKind = HandsMacExecutor.classifyOpenCandidate(
            isModalAttr: false,
            subrole: "AXStandardWindow",
            hasSheets: false,
            isBrowser: true,
            hasTabs: false,
            hasPage: false
        )
        #expect(freshChromeKind == .document)

        let chromeDialogKind = HandsMacExecutor.classifyOpenCandidate(
            isModalAttr: false,
            subrole: "AXDialog",
            hasSheets: false,
            isBrowser: true,
            hasTabs: false,
            hasPage: false
        )
        #expect(chromeDialogKind == .panel)

        let freshWin = HandsWindows.Info(id: 501, pid: 900, app: "Google Chrome", title: "New Tab", bounds: CGRect(x: 0, y: 0, width: 1200, height: 800), onScreen: true)
        let tabbedWin = HandsWindows.Info(id: 502, pid: 900, app: "Google Chrome", title: "Wiki", bounds: CGRect(x: 0, y: 0, width: 1200, height: 800), onScreen: true)
        let dialogWin = HandsWindows.Info(id: 503, pid: 900, app: "Google Chrome", title: "", bounds: CGRect(x: 0, y: 0, width: 300, height: 200), onScreen: true)

        #expect(HandsMacExecutor.rankOpenCandidates([(freshWin, freshChromeKind), (dialogWin, chromeDialogKind)]).map(\.id) == [501])
        #expect(HandsMacExecutor.rankOpenCandidates([(freshWin, freshChromeKind), (tabbedWin, .tabs)]).map(\.id) == [502, 501])
    }
}
