import Foundation
import Testing
@testable import StacklingKit

struct CleanupTests {
    let taken = Date(timeIntervalSinceReferenceDate: 800_000_000)
    let day: TimeInterval = 86_400

    private func plan(_ note: UsageNote, edited: Bool = false, used: Int = 3, untouched: Int = 14) -> Cleanup.Plan? {
        Cleanup.plan(note: note, created: taken, edited: edited, usedDays: used, untouchedDays: untouched)
    }

    @Test func untouchedShotsGoAfterTwoWeeks() {
        #expect(plan(UsageNote()) == .init(date: taken + 14 * day, reason: .untouched))
    }

    @Test func usedShotsGoThreeDaysAfterTheirLastUse() {
        let lastUse = taken + 5 * day
        #expect(plan(UsageNote(uses: 2, lastUsed: lastUse)) == .init(date: lastUse + 3 * day, reason: .used))
    }

    @Test func keptAndEditedShotsStay() {
        #expect(plan(UsageNote(uses: 1, lastUsed: taken, keep: true)) == nil)
        #expect(plan(UsageNote(), edited: true) == nil)
    }

    @Test func zeroDaysMeansNever() {
        #expect(plan(UsageNote(), untouched: 0) == nil)
        #expect(plan(UsageNote(uses: 1, lastUsed: taken), used: 0) == nil)
    }

    @Test func saysWhenInPlainWords() {
        let now = Date()
        #expect(Cleanup.when(now, now: now) == "today")
        #expect(Cleanup.when(now + day, now: now) == "tomorrow")
        #expect(Cleanup.when(now + 3 * day, now: now) == "in 3 days")
    }

    @Test func theNoteLivesOnTheFileAndMovesWithIt() throws {
        let folder = try TempFolder()
        let shot = try folder.file("Screenshot a.png")
        #expect(Usage.read(shot) == UsageNote())

        Usage.used(shot, how: "copy", at: taken)
        Usage.used(shot, how: "drag", at: taken + day)
        Usage.noteSource(CaptureSource(app: "Terminal", window: "zsh"), for: shot)
        Usage.setKeep(shot, true)

        let moved = folder.url.appendingPathComponent("Renamed.png")
        try FileManager.default.moveItem(at: shot, to: moved)
        #expect(Usage.read(moved) == UsageNote(uses: 2, lastUsed: taken + day, keep: true, app: "Terminal", window: "zsh"))
    }
}

@MainActor
struct CleanupSelectionTests {
    /// Approved cut: cleanup must not select a file that already sits in a subfolder.
    @Test func cleanupDoesNotSelectAFileInASubfolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let loose = root.appendingPathComponent("Screenshot loose.png")
        let folder = root.appendingPathComponent("Bugs", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let filed = folder.appendingPathComponent("Screenshot filed.png")
        let png = Data([0x89, 0x50, 0x4e, 0x47])
        try png.write(to: loose)
        try png.write(to: filed)
        let selected = Library.looseCaptures(in: root).map { $0.url.standardizedFileURL }
        #expect(selected.contains(loose.standardizedFileURL))
        #expect(!selected.contains(filed.standardizedFileURL))
    }
}

struct LibraryTileTests {
    @Test func defaultNamesDropTheDate() {
        func item(_ name: String) -> LibraryIndex.Item {
            LibraryIndex.Item(url: URL(fileURLWithPath: "/x/\(name).png"), kind: .still, created: Date(), folder: nil)
        }
        #expect(item("Screenshot 2026-09-25 at 15.49.57").shortName == "Screenshot 15.49.57")
        #expect(item("Screen Recording 2026-09-25 at 09.01.02 (2)").shortName == "Screen Recording 09.01.02 (2)")
        #expect(item("checkout-bug").shortName == "checkout-bug")
    }
}
