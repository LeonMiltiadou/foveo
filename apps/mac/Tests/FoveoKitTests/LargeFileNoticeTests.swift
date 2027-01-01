import AppKit
import Foundation
import SwiftUI
import Testing
@testable import FoveoKit

@Suite struct LargeFileNoticeTests {
    private func makeLargeFile(in dir: URL, name: String, bytes: Int64) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.close()
        return url
    }

    private func makeIsolatedDefaults() -> (UserDefaults, String) {
        let suite = "foveo.test.large-file.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @MainActor @Test func launchSurfacesLargeFileNonBlockinglyWithoutModalOrActivation() async throws {
        Outside.makeInert()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let nested = root.appendingPathComponent("Screen Recordings", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try makeLargeFile(in: nested, name: "wezterm-session.mov", bytes: LargeFileNotice.byteLimit + 1)

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = LargeFileNoticeStore(defaults: defaults)
        let blockedBefore = Outside.blocked.count
        DiagnosticLog.flush()
        let logCountBefore = DiagnosticFileLogger.shared.recentLines(maxLines: 10_000).count

        // Schedule runs asynchronously off MainActor and updates the in-app banner without any modal or focus steal.
        await LargeFileNotice.schedule(in: root, store: store).value

        #expect(Outside.blocked.count == blockedBefore)
        #expect(store.isVisible)
        #expect(store.items.map(\.url.lastPathComponent) == ["wezterm-session.mov"])
        #expect(store.title == "A file over 1 GB is in your library")
        #expect(store.summaryLine.contains("wezterm-session.mov"))
        #expect(store.summaryLine.contains("Screen Recordings"))

        DiagnosticLog.flush()
        let allLogs = DiagnosticFileLogger.shared.recentLines(maxLines: 10_000)
        let newLogs = Array(allLogs.dropFirst(logCountBefore))
        #expect(newLogs.contains { $0.contains("\"event\":\"large_file.detected\"") && $0.contains("\"visibleCount\":1") })

        // Clicking Show in Finder still goes through Outside.allows("finder").
        store.showInFinder()
        #expect(Outside.blocked.last == "finder")

        // The banner renders cleanly within Studio's minimum content width without clipping.
        let banner = NSHostingView(rootView: LargeFileBanner(store: store).frame(width: 682))
        #expect(banner.fittingSize.width <= 682)
        #expect(banner.fittingSize.height > 0 && banner.fittingSize.height < 80)
    }

    @MainActor @Test func dismissRemembersFingerprintAcrossRelaunchesAndSurfacesNewLargeFiles() throws {
        Outside.makeInert()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let nested = root.appendingPathComponent("Screen Recordings", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try makeLargeFile(in: nested, name: "old-recording.mov", bytes: LargeFileNotice.byteLimit + 10)

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = LargeFileNoticeStore(defaults: defaults)
        LargeFileNotice.present(LargeFileNotice.find(in: root), in: root, store: store)
        #expect(store.isVisible)
        #expect(store.items.count == 1)

        // Dismissing hides the notice and remembers the file fingerprint.
        store.dismiss()
        #expect(!store.isVisible)

        // Simulated relaunch with a fresh store backed by the same UserDefaults stays quiet for the dismissed file.
        let relaunched = LargeFileNoticeStore(defaults: defaults)
        LargeFileNotice.present(LargeFileNotice.find(in: root), in: root, store: relaunched)
        #expect(!relaunched.isVisible)
        #expect(relaunched.items.isEmpty)

        // A new >1 GB file surfaces while the previously dismissed file stays hidden.
        _ = try makeLargeFile(in: nested, name: "new-recording.mov", bytes: LargeFileNotice.byteLimit + 500_000)
        LargeFileNotice.present(LargeFileNotice.find(in: root), in: root, store: relaunched)
        #expect(relaunched.isVisible)
        #expect(relaunched.items.map(\.url.lastPathComponent) == ["new-recording.mov"])

        // Modifying the dismissed file's size changes its fingerprint and surfaces it again.
        let handle = try FileHandle(forWritingTo: first)
        try handle.truncate(atOffset: UInt64(LargeFileNotice.byteLimit + 2_000_000))
        try handle.close()
        LargeFileNotice.present(LargeFileNotice.find(in: root), in: root, store: relaunched)
        #expect(relaunched.items.map(\.url.lastPathComponent) == ["old-recording.mov", "new-recording.mov"])
        #expect(relaunched.title == "2 files over 1 GB are in your library")
        #expect(relaunched.summaryLine.contains("+1 more"))

        // Subsecond mtime changes on an otherwise identical file produce a distinct fingerprint and resurface it.
        relaunched.dismiss()
        #expect(!relaunched.isVisible)
        let subsecondV1 = LargeFileNotice.Found(url: first, bytes: LargeFileNotice.byteLimit + 10, modified: Date(timeIntervalSince1970: 1_700_000_000.1))
        let subsecondV2 = LargeFileNotice.Found(url: first, bytes: LargeFileNotice.byteLimit + 10, modified: Date(timeIntervalSince1970: 1_700_000_000.2))
        #expect(subsecondV1.fingerprint != subsecondV2.fingerprint)
        LargeFileNotice.present([subsecondV1], in: root, store: relaunched)
        #expect(relaunched.isVisible)
        relaunched.dismiss()
        LargeFileNotice.present([subsecondV1], in: root, store: relaunched)
        #expect(!relaunched.isVisible)
        LargeFileNotice.present([subsecondV2], in: root, store: relaunched)
        #expect(relaunched.isVisible)
    }

    @Test func launchPlanStartsLocalInboxAndHandsBeforeLibraryIndex() {
        let plan = LaunchStep.plan(dev: false)
        let inboxIdx = plan.firstIndex(of: .localInbox)
        let handsIdx = plan.firstIndex(of: .hands)
        let libraryIdx = plan.firstIndex(of: .libraryIndex)
        #expect(inboxIdx != nil && handsIdx != nil && libraryIdx != nil)
        if let inboxIdx, let handsIdx, let libraryIdx {
            #expect(inboxIdx < libraryIdx)
            #expect(handsIdx < libraryIdx)
        }
    }

    @Test func aFileOverOneGigabyteInAFolderIsListedAndASmallFileIsNot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let nested = root.appendingPathComponent("Screen Recordings", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let huge = try makeLargeFile(in: nested, name: "wezterm-session.mov", bytes: LargeFileNotice.byteLimit + 1)

        let small = root.appendingPathComponent("Screenshot small.png")
        FileManager.default.createFile(atPath: small.path, contents: Data("png".utf8))
        _ = try makeLargeFile(in: nested, name: "exactly-one-gigabyte.mov", bytes: LargeFileNotice.byteLimit)

        let found = LargeFileNotice.find(in: root)
        #expect(found.map(\.url.lastPathComponent) == ["wezterm-session.mov"])
        #expect(found.first?.bytes == LargeFileNotice.byteLimit + 1)
        #expect(LargeFileNotice.place(of: huge, in: root) == "Screen Recordings")
        #expect(LargeFileNotice.place(of: small, in: root) == "the top of the library")
        let line = LargeFileNotice.lines(for: found, in: root).first
        #expect(line?.contains("wezterm-session.mov") == true)
        #expect(line?.contains("Screen Recordings") == true)
        #expect(line?.contains("GB") == true)
    }
}
