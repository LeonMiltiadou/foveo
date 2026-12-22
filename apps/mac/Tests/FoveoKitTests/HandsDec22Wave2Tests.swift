import AppKit
import ApplicationServices
import Testing
@testable import FoveoKit

/// Wave 2 regression suite for Dec 22 macOS user-test fixes:
/// - Unified `OwnedWindowFamily` child-window graph & own-popover companion occlusion (`#2`, `#10b` foundation)
/// - Mid-plan Go-to-Folder dismissal unwind before `press "Save"` (`#2`)
/// - Post-scroll web link narrow re-resolution, hit-test cache settle & sticky-header nudge (`#7`)
/// - Browser `Meta+l` / `Meta+f` and toolbar focus selection tracking (`#8`)
/// - Public 4-step cross-Space `bringForward` escalation ladder & `off_screen_reason` tagging (`#3`)
@MainActor
struct HandsDec22Wave2Tests {
    init() { Outside.makeInert() }

    private func row(
        _ id: Int,
        pid: Int,
        app: String,
        title: String = "",
        layer: Int = 0,
        alpha: Double = 1.0,
        bounds: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600)
    ) -> [String: Any] {
        [
            kCGWindowNumber as String: id,
            kCGWindowOwnerPID as String: pid,
            kCGWindowOwnerName as String: app,
            kCGWindowName as String: title,
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowBounds as String: bounds.dictionaryRepresentation,
        ]
    }

    private func node(
        _ pid: Int32,
        _ axRole: String,
        _ name: String,
        identifier: String = "",
        subrole: String = "",
        enabled: Bool = true
    ) -> HandsNode {
        HandsNode(
            element: AXUIElementCreateApplication(pid),
            axRole: axRole,
            subrole: subrole,
            role: HandsAX.role(axRole, subrole),
            name: name,
            value: nil,
            enabled: enabled,
            focused: false,
            frame: CGRect(x: 0, y: 0, width: 120, height: 24),
            identifier: identifier,
            children: [],
            titleElement: nil
        )
    }

    // MARK: 1. OwnedWindowFamily & own-popover companion occlusion (#2 + #10b foundation)

    @Test func testOwnedWindowFamilyFollowsSheetPopoverAndFormulaBox() {
        let boundID: CGWindowID = 335_280
        let boundPID: pid_t = 4201
        let boundFrame = CGRect(x: 100, y: 80, width: 1000, height: 700)

        // Parent document itself always matches.
        #expect(HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: boundID, activePID: boundPID, activeBundle: "com.apple.iWork.Numbers",
            activeRole: "AXWindow", activeSubrole: "AXStandardWindow",
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true
        ))

        // Numbers floating formula editor (borderless/floating/empty-subrole same-PID panel while bound is main).
        #expect(HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: 335_286, activePID: boundPID, activeBundle: "com.apple.iWork.Numbers",
            activeRole: "AXWindow", activeSubrole: "",
            activeBounds: CGRect(x: 240, y: 260, width: 420, height: 48),
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true
        ))
        #expect(HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: 335_287, activePID: boundPID, activeBundle: "com.apple.iWork.Numbers",
            activeRole: "AXWindow", activeSubrole: "AXFloatingWindow",
            activeBounds: CGRect(x: 240, y: 260, width: 420, height: 48),
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true
        ))

        // Chart picker popover (AXPopover child, extending past parent edge).
        #expect(HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: 335_288, activePID: boundPID, activeBundle: "com.apple.iWork.Numbers",
            activeRole: "AXPopover", activeSubrole: "AXPopover",
            activeBounds: CGRect(x: 960, y: 120, width: 320, height: 400),
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true,
            isPopoverOfBound: true
        ))

        // Attached sheet & nested Go-to-Folder sheet follow focus when sheet context is observed.
        #expect(HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: 335_310, activePID: boundPID, activeBundle: "com.apple.iWork.Numbers",
            activeRole: "AXSheet", activeSubrole: "",
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true,
            isAttachedSheet: true, allowUnobservedSheets: true
        ))
        #expect(HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: 335_322, activePID: boundPID, activeBundle: "com.apple.iWork.Numbers",
            activeRole: "AXSheet", activeSubrole: "",
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true,
            isNestedSheet: true, allowUnobservedSheets: true
        ))

        // Unexpected unobserved sheet stays blocked when allowUnobservedSheets == false.
        #expect(!HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: 335_310, activePID: boundPID, activeBundle: "com.apple.iWork.Numbers",
            activeRole: "AXSheet", activeSubrole: "",
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true,
            isAttachedSheet: true, allowUnobservedSheets: false
        ))

        // Verified XPC openAndSavePanelService companion overlapping bound is accepted.
        #expect(HandsWindows.isOwnedChildCandidate(
            windowID: 9001, ownerPID: 5555, ownerBundle: "com.apple.appkit.xpc.openAndSavePanelService",
            layer: 0, alpha: 1.0, bounds: CGRect(x: 180, y: 140, width: 700, height: 480),
            role: "AXWindow", subrole: "",
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true
        ))

        // HARD BOUNDARY INVARIANT 1: Sibling AXStandardWindow of the same PID is NEVER owned!
        #expect(!HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: 335_299, activePID: boundPID, activeBundle: "com.apple.iWork.Numbers",
            activeRole: "AXWindow", activeSubrole: "AXStandardWindow",
            activeBounds: CGRect(x: 120, y: 100, width: 900, height: 600),
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true
        ))

        // HARD BOUNDARY INVARIANT 2: Floating/dialog panel when bound is NOT AXMainWindow is rejected.
        #expect(!HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: 335_286, activePID: boundPID, activeBundle: "com.apple.iWork.Numbers",
            activeRole: "AXWindow", activeSubrole: "AXFloatingWindow",
            activeBounds: CGRect(x: 240, y: 260, width: 420, height: 48),
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: false
        ))

        // HARD BOUNDARY INVARIANT 3: Any window of an unrelated PID (non-panel-service) is NEVER owned.
        #expect(!HandsWindows.matchesOwnedFamilyFocus(
            activeWindowID: 77_001, activePID: 9999, activeBundle: "com.apple.TextEdit",
            activeRole: "AXWindow", activeSubrole: "AXFloatingWindow",
            activeBounds: CGRect(x: 200, y: 200, width: 400, height: 300),
            boundID: boundID, boundPID: boundPID, boundFrame: boundFrame, boundIsMain: true
        ))

        // #10b Foundation: ownedCompanions includes own Chart picker popover extending >8pt past edge
        // and formula box, while NEVER including sibling AXStandardWindow or unrelated app.
        let popoverBounds = CGRect(x: 960, y: 120, width: 320, height: 400) // extends 180pt past boundFrame.maxX (1100)
        let formulaBounds = CGRect(x: 300, y: 260, width: 380, height: 44)
        let siblingBounds = CGRect(x: 140, y: 120, width: 900, height: 600)
        let externalBounds = CGRect(x: 200, y: 200, width: 500, height: 400)

        let rows: [[String: Any]] = [
            row(335_288, pid: Int(boundPID), app: "Numbers", title: "", layer: 0, bounds: popoverBounds),
            row(335_286, pid: Int(boundPID), app: "Numbers", title: "", layer: 0, bounds: formulaBounds),
            row(335_299, pid: Int(boundPID), app: "Numbers", title: "Other Sheet.numbers", layer: 0, bounds: siblingBounds),
            row(77_001, pid: 9999, app: "Notes", title: "Notes", layer: 0, bounds: externalBounds),
            row(Int(boundID), pid: Int(boundPID), app: "Numbers", title: "Budget.numbers", layer: 0, bounds: boundFrame),
        ]
        let subroles: [CGWindowID: String] = [
            boundID: "AXStandardWindow",
            335_286: "", // borderless formula box with empty subrole
            335_299: "AXStandardWindow", // sibling document!
            // 335_288 intentionally omitted from AXWindows (unlisted popover extending past edge)
        ]

        let companions = HandsWindows.ownedCompanions(
            of: boundID, pid: boundPID, rows: rows, subroles: subroles, boundIsMain: true
        )
        #expect(companions.contains(335_288), "Chart picker popover intersecting main window must be a companion")
        #expect(companions.contains(335_286), "Floating formula box with empty subrole must be a companion")
        #expect(!companions.contains(335_299), "Sibling AXStandardWindow must NEVER be a companion")
        #expect(!companions.contains(77_001), "External process window must NEVER be a companion")

        // Point inside Chart picker popover (over parent) passes cover() == .clear!
        let popoverRows = [rows[0], rows[4]]
        #expect(HandsWindows.cover(
            at: CGPoint(x: 1020, y: 220), in: popoverRows, me: 1,
            window: boundID, pid: boundPID, companions: companions, security: { _ in false }
        ) == .clear)

        // Sibling AXStandardWindow STILL triggers .covered!
        let siblingRows = [rows[2], rows[4]]
        guard case .covered(let siblingBlocker) = HandsWindows.cover(
            at: CGPoint(x: 400, y: 300), in: siblingRows, me: 1,
            window: boundID, pid: boundPID, companions: companions, security: { _ in false }
        ) else {
            Issue.record("Expected sibling AXStandardWindow to remain an occluding blocker")
            return
        }
        #expect(siblingBlocker.id == 335_299)

        // Unresponsive AX (empty subroles) never blindly adopts unlisted windows.
        let emptyAX = HandsWindows.ownedCompanions(
            of: boundID, pid: boundPID, rows: rows, subroles: [:], boundIsMain: true
        )
        #expect(emptyAX.isEmpty)
    }

    // MARK: 2. Mid-plan Go-to-Folder dismissal unwind before press "Save" (#2)

    @Test func testMidPlanGoToFolderDismissThenPressSaveSucceeds() {
        // After Step 1 (`Enter` in Go to Folder) cleanly dismisses `panel.location`, Step 2
        // (`press "Save"`, `requireFieldFocus == false`) unwinds cleanly to the parent Save sheet!
        #expect(HandsMacExecutor.SavePanel.canUnwindLocation(
            hasLocation: true,
            needsLook: false,
            locationDismissed: true,
            parentSheetAttached: true,
            parentNestedSheetsEmpty: true,
            parentControlsIntact: true,
            activeMatchesParent: true,
            requireFieldFocus: false
        ))

        // Safety invariant: a stale untargeted `key "Enter"` (`requireFieldFocus == true`) when
        // the parent Save field is NOT focused must STILL be rejected (never accidentally pressing Save).
        #expect(!HandsMacExecutor.SavePanel.canUnwindLocation(
            hasLocation: true,
            needsLook: false,
            locationDismissed: true,
            parentSheetAttached: true,
            parentNestedSheetsEmpty: true,
            parentControlsIntact: true,
            activeMatchesParent: true,
            requireFieldFocus: true,
            parentFieldFocused: false
        ))

        // Fails closed when Go to Folder has NOT dismissed yet.
        #expect(!HandsMacExecutor.SavePanel.canUnwindLocation(
            hasLocation: true,
            needsLook: false,
            locationDismissed: false,
            parentSheetAttached: true,
            parentNestedSheetsEmpty: true,
            parentControlsIntact: true,
            activeMatchesParent: true,
            requireFieldFocus: false
        ))

        // Fails closed when `needsLook == true`.
        #expect(!HandsMacExecutor.SavePanel.canUnwindLocation(
            hasLocation: true,
            needsLook: true,
            locationDismissed: true,
            parentSheetAttached: true,
            parentNestedSheetsEmpty: true,
            parentControlsIntact: true,
            activeMatchesParent: true,
            requireFieldFocus: false
        ))

        // Fails closed if another nested sheet (e.g. Replace confirmation alert) appeared.
        #expect(!HandsMacExecutor.SavePanel.canUnwindLocation(
            hasLocation: true,
            needsLook: false,
            locationDismissed: true,
            parentSheetAttached: true,
            parentNestedSheetsEmpty: false,
            parentControlsIntact: true,
            activeMatchesParent: true,
            requireFieldFocus: false
        ))

        // Fails closed if parent Save/Cancel controls are gone or active window moved elsewhere.
        #expect(!HandsMacExecutor.SavePanel.canUnwindLocation(
            hasLocation: true,
            needsLook: false,
            locationDismissed: true,
            parentSheetAttached: true,
            parentNestedSheetsEmpty: true,
            parentControlsIntact: false,
            activeMatchesParent: true,
            requireFieldFocus: false
        ))
        #expect(!HandsMacExecutor.SavePanel.canUnwindLocation(
            hasLocation: true,
            needsLook: false,
            locationDismissed: true,
            parentSheetAttached: true,
            parentNestedSheetsEmpty: true,
            parentControlsIntact: true,
            activeMatchesParent: false,
            requireFieldFocus: false
        ))
    }

    // MARK: 3. Post-scroll web link re-resolution & hit-test settle (#7)

    @Test func testPostScrollWebLinkReResolvesAndSettlesHitTest() {
        let targetFP = "AXLink|||History"

        // 1. Unique match after Chromium recycles the link handle succeeds (with normalized whitespace/case).
        let uniqueCandidates = [
            HandsMacExecutor.WebNodeMatchCandidate(
                id: 7, role: "link", name: "  History  ", fingerprint: targetFP,
                matchesParent: false, occurrenceInParent: nil, secure: false, refuses: false
            ),
            HandsMacExecutor.WebNodeMatchCandidate(
                id: 8, role: "link", name: "References", fingerprint: "AXLink|||References",
                matchesParent: false, occurrenceInParent: nil, secure: false, refuses: false
            ),
        ]
        #expect(HandsMacExecutor.selectPostScrollWebCandidate(
            targetRole: "link", targetName: "History", targetFingerprint: targetFP,
            targetOccurrenceInParent: nil, candidates: uniqueCandidates
        ) == 7)

        // 2. Ambiguous match (multiple identical links without unique parent+occurrence) refuses fail-closed!
        let ambiguousCandidates = [
            HandsMacExecutor.WebNodeMatchCandidate(
                id: 1, role: "link", name: "Edit", fingerprint: "AXLink|||Edit",
                matchesParent: false, occurrenceInParent: 0, secure: false, refuses: false
            ),
            HandsMacExecutor.WebNodeMatchCandidate(
                id: 2, role: "link", name: "Edit", fingerprint: "AXLink|||Edit",
                matchesParent: false, occurrenceInParent: 0, secure: false, refuses: false
            ),
        ]
        #expect(HandsMacExecutor.selectPostScrollWebCandidate(
            targetRole: "link", targetName: "Edit", targetFingerprint: "AXLink|||Edit",
            targetOccurrenceInParent: nil, candidates: ambiguousCandidates
        ) == nil)
        #expect(HandsMacExecutor.selectPostScrollWebCandidate(
            targetRole: "link", targetName: "Edit", targetFingerprint: "AXLink|||Edit",
            targetOccurrenceInParent: 0, candidates: ambiguousCandidates
        ) == nil)

        // 3. Multiple identical links disambiguated by exact recorded parent + sibling occurrence index succeeds!
        let parentScopedCandidates = [
            HandsMacExecutor.WebNodeMatchCandidate(
                id: 10, role: "link", name: "Edit", fingerprint: "AXLink|||Edit",
                matchesParent: false, occurrenceInParent: 0, secure: false, refuses: false
            ),
            HandsMacExecutor.WebNodeMatchCandidate(
                id: 11, role: "link", name: "Edit", fingerprint: "AXLink|||Edit",
                matchesParent: true, occurrenceInParent: 0, secure: false, refuses: false
            ),
            HandsMacExecutor.WebNodeMatchCandidate(
                id: 12, role: "link", name: "Edit", fingerprint: "AXLink|||Edit",
                matchesParent: true, occurrenceInParent: 1, secure: false, refuses: false
            ),
        ]
        #expect(HandsMacExecutor.selectPostScrollWebCandidate(
            targetRole: "link", targetName: "Edit", targetFingerprint: "AXLink|||Edit",
            targetOccurrenceInParent: 1, candidates: parentScopedCandidates
        ) == 12)

        // 4. Partial walk or secure/refusing target always fails closed.
        #expect(HandsMacExecutor.selectPostScrollWebCandidate(
            targetRole: "link", targetName: "History", targetFingerprint: targetFP,
            targetOccurrenceInParent: nil, candidates: uniqueCandidates, partialWalk: true
        ) == nil)
        let disabledCandidate = [
            HandsMacExecutor.WebNodeMatchCandidate(
                id: 9, role: "link", name: "History", fingerprint: targetFP,
                matchesParent: true, occurrenceInParent: 0, secure: false, refuses: true
            ),
        ]
        #expect(HandsMacExecutor.selectPostScrollWebCandidate(
            targetRole: "link", targetName: "History", targetFingerprint: targetFP,
            targetOccurrenceInParent: 0, candidates: disabledCandidate
        ) == nil)

        // 5. Chromium stale hit-test cache settle: 1 stale frame followed by settled hit succeeds without nudging.
        var hitAttempt = 0
        let settledNoNudge = HandsMacExecutor.runSettlePageHit(
            maxPolls: 5,
            allowStickyNudge: true,
            allowed: { true },
            hitOK: {
                hitAttempt += 1
                return hitAttempt >= 2
            },
            stickyOccluded: { false },
            emitUpwardNudge: { Issue.record("Should not nudge when hit settles normally"); return false },
            sleepPoll: {},
            sleepAfterNudge: {}
        )
        #expect(settledNoNudge.matched && settledNoNudge.polls == 2 && !settledNoNudge.nudged)

        // 6. Sticky navbar occlusion in top 15% of viewport triggers ONE upward nudge and succeeds on re-verify.
        let viewport = CGRect(x: 0, y: 100, width: 1200, height: 800) // top 15% is y <= 220
        let underHeaderFrame = CGRect(x: 200, y: 140, width: 140, height: 24)
        let midPageFrame = CGRect(x: 200, y: 420, width: 140, height: 24)
        let bannerAncestors = [(axRole: "AXGroup", subrole: "AXLandmarkBanner", ariaRole: "banner")]
        let navAncestors = [(axRole: "AXGroup", subrole: "", ariaRole: "navigation")]
        let plainAncestors = [(axRole: "AXGroup", subrole: "", ariaRole: "main")]

        #expect(HandsMacExecutor.isStickyHeaderOccluded(targetFrame: underHeaderFrame, viewport: viewport, hitAncestors: bannerAncestors))
        #expect(HandsMacExecutor.isStickyHeaderOccluded(targetFrame: underHeaderFrame, viewport: viewport, hitAncestors: navAncestors))
        #expect(!HandsMacExecutor.isStickyHeaderOccluded(targetFrame: midPageFrame, viewport: viewport, hitAncestors: bannerAncestors))
        #expect(!HandsMacExecutor.isStickyHeaderOccluded(targetFrame: underHeaderFrame, viewport: viewport, hitAncestors: plainAncestors))

        var nudgedCount = 0
        let settledAfterNudge = HandsMacExecutor.runSettlePageHit(
            maxPolls: 3,
            allowStickyNudge: true,
            allowed: { true },
            hitOK: { nudgedCount == 1 },
            stickyOccluded: { true },
            emitUpwardNudge: { nudgedCount += 1; return true },
            sleepPoll: {},
            sleepAfterNudge: {}
        )
        #expect(settledAfterNudge.matched && settledAfterNudge.nudged && nudgedCount == 1)

        // 7. Approved consequential button (`allowStickyNudge == false`) refuses without nudging.
        let blockedApproved = HandsMacExecutor.runSettlePageHit(
            maxPolls: 3,
            allowStickyNudge: false,
            allowed: { true },
            hitOK: { false },
            stickyOccluded: { true },
            emitUpwardNudge: { Issue.record("Must not nudge when allowStickyNudge is false"); return true },
            sleepPoll: {},
            sleepAfterNudge: {}
        )
        #expect(!blockedApproved.matched && !blockedApproved.nudged)

        // 8. Takeover/pause aborts immediately.
        var pollsBeforeAbort = 0
        let aborted = HandsMacExecutor.runSettlePageHit(
            maxPolls: 5,
            allowStickyNudge: true,
            allowed: { pollsBeforeAbort == 0 },
            hitOK: { pollsBeforeAbort += 1; return false },
            stickyOccluded: { true },
            emitUpwardNudge: { Issue.record("Must not nudge after takeover"); return true },
            sleepPoll: {},
            sleepAfterNudge: {}
        )
        #expect(!aborted.matched && !aborted.nudged && aborted.polls == 1)
    }

    // MARK: 4. Browser Meta+l / Meta+f selection tracking (#8)

    @Test func testBrowserAddressBarCmdLSelectionTracked() {
        // Meta+l and Meta+f focus-and-select ONLY inside browsers.
        #expect(HandsKeys.focusesAndSelects("Meta+l", inBrowser: true))
        #expect(HandsKeys.focusesAndSelects("Meta+L", inBrowser: true))
        #expect(HandsKeys.focusesAndSelects("Meta+f", inBrowser: true))
        #expect(HandsKeys.focusesAndSelects("Meta+F", inBrowser: true))
        #expect(!HandsKeys.focusesAndSelects("Meta+l", inBrowser: false))
        #expect(!HandsKeys.focusesAndSelects("Meta+f", inBrowser: false))
        #expect(!HandsKeys.focusesAndSelects("Meta+Shift+l", inBrowser: true))
        #expect(!HandsKeys.focusesAndSelects("Control+l", inBrowser: true))

        // HandsKeys.selects honors inBrowser without breaking non-browser behavior.
        #expect(HandsKeys.selects("Meta+l", inBrowser: true))
        #expect(HandsKeys.selects("Meta+f", inBrowser: true))
        #expect(!HandsKeys.selects("Meta+l", inBrowser: false))
        #expect(!HandsKeys.selects("Meta+l"))
        #expect(HandsKeys.selects("Meta+a"))
        #expect(HandsKeys.selects("Control+a"))
        #expect(HandsKeys.selects("Shift+ArrowRight"))
        #expect(!HandsKeys.selects("ArrowRight"))

        // recordKeyboard selection tracking policy:
        #expect(HandsMacExecutor.shouldTrackSelection(verb: "key", key: "Meta+l", inBrowser: true, isBrowserToolbarFocus: false))
        #expect(HandsMacExecutor.shouldTrackSelection(verb: "key", key: "Meta+f", inBrowser: true, isBrowserToolbarFocus: false))
        #expect(!HandsMacExecutor.shouldTrackSelection(verb: "key", key: "Meta+l", inBrowser: false, isBrowserToolbarFocus: false))
        #expect(HandsMacExecutor.shouldTrackSelection(verb: "focus", key: "", inBrowser: true, isBrowserToolbarFocus: true))
        #expect(!HandsMacExecutor.shouldTrackSelection(verb: "focus", key: "", inBrowser: true, isBrowserToolbarFocus: false))
        #expect(!HandsMacExecutor.shouldTrackSelection(verb: "focus", key: "", inBrowser: false, isBrowserToolbarFocus: true))
        #expect(HandsMacExecutor.shouldTrackSelection(verb: "select_text", key: "", inBrowser: false, isBrowserToolbarFocus: false))
        #expect(!HandsMacExecutor.shouldTrackSelection(verb: "type", key: "", inBrowser: true, isBrowserToolbarFocus: true))
    }

    // MARK: 5. Cross-Space bringForward escalation ladder & off_screen_reason (#3)

    @Test func testCrossSpaceBringForwardFallbackOrder() {
        // 1. AX resolves BEFORE activate and window becomes visible right after activate -> stops early.
        var visible = false
        let fastPath = HandsMacExecutor.runBringForwardLadder(
            hasInitialElement: false,
            windowTitle: "Receipts",
            canFocusWindow: true,
            isLiveExternalApp: true,
            resolveAX: { true },
            axMainAndRaise: {},
            activateApp: { visible = true },
            openAppForSpaceSwitch: { Issue.record("Should not call openApplication once already visible") },
            pressWindowMenu: { _ in Issue.record("Should not call Window menu once already visible"); return false },
            isVisible: { visible },
            waitVisible: { _ in visible },
            allowed: { true }
        )
        #expect(fastPath.visible)
        #expect(fastPath.steps == [.resolveAXBeforeActivate, .axMainAndRaise, .activateApplication])

        // 2. Off-Space Finder window omitted from AXWindows & Finder focuses Desktop on Space 1 ->
        // escalates through openApplication -> Window menu fallback ("Receipts") and waits up to 1.2s!
        var menuTitlePressed: String?
        var menuWaitDuration: TimeInterval = 0
        var spaceSwitched = false
        let fallbackPath = HandsMacExecutor.runBringForwardLadder(
            hasInitialElement: false,
            windowTitle: "Receipts",
            canFocusWindow: true,
            isLiveExternalApp: true,
            resolveAX: { false }, // AXWindows omits off-Space window
            axMainAndRaise: { Issue.record("Should not call axMainAndRaise when AX element is nil") },
            activateApp: {},
            openAppForSpaceSwitch: {},
            pressWindowMenu: { title in
                menuTitlePressed = title
                spaceSwitched = true
                return true
            },
            isVisible: { spaceSwitched },
            waitVisible: { timeout in
                if spaceSwitched { menuWaitDuration = timeout }
                return spaceSwitched
            },
            allowed: { true }
        )
        #expect(fallbackPath.visible)
        #expect(fallbackPath.steps == [
            .resolveAXBeforeActivate,
            .activateApplication,
            .openApplicationSpaceSwitch,
            .windowMenuFallback,
        ])
        #expect(menuTitlePressed == "Receipts")
        #expect(menuWaitDuration >= 1.2)

        // 3. Lightweight focus transfer (`allowSpaceSwitchFallback == false`) never calls openApplication or Window menu.
        let noFallback = HandsMacExecutor.runBringForwardLadder(
            hasInitialElement: true,
            windowTitle: "Notes",
            canFocusWindow: true,
            isLiveExternalApp: true,
            allowSpaceSwitchFallback: false,
            resolveAX: { false },
            axMainAndRaise: {},
            activateApp: {},
            openAppForSpaceSwitch: { Issue.record("Must not call openApplication when fallback disabled") },
            pressWindowMenu: { _ in Issue.record("Must not call Window menu when fallback disabled"); return false },
            isVisible: { false },
            waitVisible: { _ in false },
            allowed: { true }
        )
        #expect(!noFallback.visible)
        #expect(noFallback.steps == [.axMainAndRaise, .activateApplication])

        // 4. Takeover/pause aborts immediately before running Window menu fallback.
        var stillAllowed = true
        let aborted = HandsMacExecutor.runBringForwardLadder(
            hasInitialElement: false,
            windowTitle: "Receipts",
            canFocusWindow: true,
            isLiveExternalApp: true,
            resolveAX: { false },
            axMainAndRaise: {},
            activateApp: { stillAllowed = false },
            openAppForSpaceSwitch: { Issue.record("Must abort after takeover") },
            pressWindowMenu: { _ in Issue.record("Must abort after takeover"); return false },
            isVisible: { false },
            waitVisible: { _ in false },
            allowed: { stillAllowed }
        )
        #expect(!aborted.visible)
        #expect(aborted.steps == [.resolveAXBeforeActivate, .activateApplication])

        // 5. Window menu choice lookup requires exact unique enabled match.
        let choices = [
            node(100, "AXMenuItem", "Receipts", enabled: true),
            node(101, "AXMenuItem", "Duplicate", enabled: true),
            node(102, "AXMenuItem", "Duplicate", enabled: true),
            node(103, "AXMenuItem", "DisabledDoc", enabled: false),
        ]
        #expect(HandsMacExecutor.windowMenuChoice(matching: "Receipts", in: choices)?.name == "Receipts")
        #expect(HandsMacExecutor.windowMenuChoice(matching: "Duplicate", in: choices) == nil)
        #expect(HandsMacExecutor.windowMenuChoice(matching: "DisabledDoc", in: choices) == nil)
        #expect(HandsMacExecutor.windowMenuChoice(matching: "", in: choices) == nil)

        // 6. off_screen_reason tagging distinguishes minimized vs other_space cleanly.
        #expect(HandsMacExecutor.offScreenReason(visible: true, parkedAsMinimized: false, axMinimized: false) == nil)
        #expect(HandsMacExecutor.offScreenReason(visible: false, parkedAsMinimized: true, axMinimized: nil) == "minimized")
        #expect(HandsMacExecutor.offScreenReason(visible: false, parkedAsMinimized: false, axMinimized: true) == "minimized")
        #expect(HandsMacExecutor.offScreenReason(visible: false, parkedAsMinimized: false, axMinimized: false) == "other_space")
        #expect(HandsMacExecutor.offScreenReason(visible: false, parkedAsMinimized: false, axMinimized: nil) == "other_space")

        // 7. Exported offSpaceWindowDetail helper formats clear diagnostic for Wave 3's open new_window fallback.
        let detail = HandsMacExecutor.offSpaceWindowDetail(
            app: "Finder",
            windows: [HandsWindows.Info(id: 12345, pid: 200, app: "Finder", title: "Receipts", bounds: .zero, onScreen: false)]
        )
        #expect(detail.contains("Finder has 1 open window on another desktop (window:12345 \"Receipts\")"))
        #expect(detail.contains("new_window: true"))
    }
}
