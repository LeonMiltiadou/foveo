import Foundation
import os
import Testing
@testable import FoveoKit

/// A movie that appears after watching starts is a capture even when its creation date is old.
/// A still that old is not. Files already in the folder stay unimported.
@MainActor @Suite struct WatcherTests {
    @Test func aMovieTwoMinutesOldIsAddedAndAStillThatOldIsNot() throws {
        let folder = try TempFolder()
        let now = Date()
        let twoMinutesAgo = now.addingTimeInterval(-120)
        let already = try folder.file("Screen Recording already.mov", created: twoMinutesAgo)
        let store = ShotStore()
        let watcher = ScreenshotWatcher(store: store)
        watcher.rememberExisting(in: folder.url)
        watcher.scan(now: now)
        #expect(store.shots.isEmpty, "a movie already in the folder when watching starts stays unimported")

        let movie = try folder.file("Screen Recording 2026-09-25 at 21.26.45.mov", created: twoMinutesAgo)
        let still = try folder.file("Screenshot 2026-09-25 at 21.26.38.png", created: twoMinutesAgo)
        watcher.scan(now: now)

        let added = Set(store.shots.map { $0.url.standardizedFileURL })
        #expect(added.contains(movie.standardizedFileURL), "a movie that appears with a creation date two minutes old is added")
        #expect(!added.contains(still.standardizedFileURL), "a still that old is not added")
        #expect(!added.contains(already.standardizedFileURL))
    }

    @Test func launchPlanStartsLocalInboxAndHandsBeforeWatchingScreenshots() throws {
        let plan = LaunchStep.plan(dev: false)
        let localInbox = try #require(plan.firstIndex(of: .localInbox))
        let hands = try #require(plan.firstIndex(of: .hands))
        let watch = try #require(plan.firstIndex(of: .watchScreenshots))
        #expect(localInbox < watch, "LocalHub must initialize before screenshot folder watching begins")
        #expect(hands < watch, "Hands must initialize before screenshot folder watching begins")
    }

    @Test(.timeLimit(.minutes(1)))
    func startDoesNotBlockMainThreadOrHubWhenInitialListingStalls() async throws {
        let folder = try TempFolder()
        let now = Date()
        let already = try folder.file("Screen Recording already.mov", created: now.addingTimeInterval(-120))
        let state = OSAllocatedUnfairLock(initialState: (calls: 0, ranOnMain: false, entered: false))
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }

        let store = ShotStore()
        let watcher = ScreenshotWatcher(
            store: store,
            folderProvider: { folder.url },
            listDirectory: { url in
                let shouldBlock = state.withLock { s -> Bool in
                    s.calls += 1
                    if Thread.isMainThread { s.ranOnMain = true }
                    if s.calls == 1 {
                        s.entered = true
                        return true
                    }
                    return false
                }
                if shouldBlock {
                    _ = release.wait(timeout: .now() + 10)
                }
                return ScreenshotWatcher.listContents(of: url)
            }
        )
        defer { watcher.stop() }

        let startBegin = Date()
        watcher.start()
        let elapsed = Date().timeIntervalSince(startBegin)
        #expect(elapsed < 0.5, "start() must return immediately without waiting on directory enumeration")

        let enteredDeadline = Date().addingTimeInterval(3)
        while !state.withLock({ $0.entered }), Date() < enteredDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.withLock { $0.entered }, "initial listing should run asynchronously")
        #expect(!state.withLock { $0.ranOnMain }, "initial listing must run off the main thread")
        #expect(!watcher.isPrimed, "watcher stays unprimed while initial directory enumeration is blocked")

        // Prove LocalHub + Hands come up cleanly on @MainActor even while Desktop enumeration is blocked.
        let hubDir = folder.url.appendingPathComponent(".foveo")
        let handsService = HandsService(directory: hubDir, liveInput: false)
        let inbox = LocalInbox(directory: hubDir, port: 0, isolated: true)
        inbox.hands = { handsService }
        defer { inbox.stop() }

        let client = try await inbox.ready()
        try await client.checkHealth()
        #expect(inbox.isRunning)
        #expect(handsService.hub != nil)

        // Create a recording while initial enumeration is still blocked (simulating a capture taken during TCC wait).
        let duringPrimeMovie = try folder.file("Screen Recording during-tcc.mov", created: now.addingTimeInterval(-120))

        // Release the simulated TCC prompt stall and verify priming completes cleanly:
        // pre-existing movie stays unimported, while the recording created during priming is preserved.
        release.signal()
        let primeDeadline = Date().addingTimeInterval(3)
        while !watcher.isPrimed, Date() < primeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(watcher.isPrimed)
        #expect(
            store.shots.map { $0.url.standardizedFileURL } == [duringPrimeMovie.standardizedFileURL],
            "a recording arriving during initial enumeration is preserved while pre-existing files stay unimported"
        )

        let freshMovie = try folder.file("Screen Recording after-tcc.mov", created: now.addingTimeInterval(-120))
        watcher.scan(now: now)
        let added = store.shots.map { $0.url.standardizedFileURL }
        #expect(Set(added) == Set([duringPrimeMovie.standardizedFileURL, freshMovie.standardizedFileURL]))
        #expect(added.count == 2, "each recording is imported exactly once")
        #expect(!added.contains(already.standardizedFileURL))
    }

    @Test(.timeLimit(.minutes(1)))
    func switchingFoldersWhileInitialListingStallsDiscardsStaleSnapshot() async throws {
        let folderA = try TempFolder()
        let folderB = try TempFolder()
        let folderAURL = folderA.url.standardizedFileURL
        let existingB = try folderB.file("Screen Recording in-b.mov", created: Date().addingTimeInterval(-120))
        let releaseA = DispatchSemaphore(value: 0)
        defer { releaseA.signal() }
        let enteredA = OSAllocatedUnfairLock(initialState: false)
        var activeFolder = folderA.url

        let store = ShotStore()
        let watcher = ScreenshotWatcher(
            store: store,
            folderProvider: { activeFolder },
            listDirectory: { url in
                if url.standardizedFileURL == folderAURL {
                    enteredA.withLock { $0 = true }
                    _ = releaseA.wait(timeout: .now() + 10)
                }
                return ScreenshotWatcher.listContents(of: url)
            }
        )
        defer { watcher.stop() }

        watcher.start()
        let enterDeadline = Date().addingTimeInterval(3)
        while !enteredA.withLock({ $0 }), Date() < enterDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(enteredA.withLock { $0 })

        activeFolder = folderB.url
        watcher.checkLocation()
        let primeDeadline = Date().addingTimeInterval(3)
        while !watcher.isPrimed, Date() < primeDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(watcher.isPrimed, "switching to folder B must prime immediately without waiting on stalled folder A")
        #expect(watcher.folder.standardizedFileURL == folderB.url.standardizedFileURL)

        var staleRejected = false
        watcher.onPrimeResult = { url, accepted in
            if url.standardizedFileURL == folderAURL, !accepted {
                staleRejected = true
            }
        }

        // Release stale folder A listing and wait deterministically until finishPriming rejects it.
        releaseA.signal()
        let staleDeadline = Date().addingTimeInterval(3)
        while !staleRejected, Date() < staleDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(staleRejected, "stale folder A listing must reach finishPriming and be rejected")
        watcher.scan(now: Date())
        let added = Set(store.shots.map { $0.url.standardizedFileURL })
        #expect(!added.contains(existingB.standardizedFileURL), "stale folder A completion must not reset folder B snapshot")
    }
}
