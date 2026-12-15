import Foundation
import Testing

/// Tests that must put something real on screen (a lab window, the Hands pill) run on CI and when asked
/// for with `FOVEO_VISIBLE_TESTS=1`. A plain local `swift test` skips them, so it never pops a window,
/// flashes a HUD, or takes focus from whoever is working. CI runs them in a step of their own, so they don't
/// hold the main thread while the rest of the suite runs: name each one in `ON_SCREEN_TESTS` in ci.yml.
enum VisibleScreenTests {
    static let enabled: Bool = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        environment["CI"] != nil || environment["FOVEO_VISIBLE_TESTS"] == "1"
    }

    static let reason: Comment = "puts a real window on screen: runs on CI, or locally with FOVEO_VISIBLE_TESTS=1"
}

@Suite struct VisibleScreenGateTests {
    @Test func runsOnCIOrWhenOptedIn() {
        #expect(!VisibleScreenTests.isEnabled([:]))
        #expect(!VisibleScreenTests.isEnabled(["FOVEO_VISIBLE_TESTS": "0"]))
        #expect(VisibleScreenTests.isEnabled(["FOVEO_VISIBLE_TESTS": "1"]))
        #expect(VisibleScreenTests.isEnabled(["CI": "true"]))
    }
}
