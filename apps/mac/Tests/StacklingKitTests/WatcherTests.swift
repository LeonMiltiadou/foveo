import Foundation
import Testing
@testable import StacklingKit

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
}
