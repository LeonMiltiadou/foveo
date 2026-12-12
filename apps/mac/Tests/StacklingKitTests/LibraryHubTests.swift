import AppKit
import Foundation
import Testing
@testable import StacklingKit

@MainActor
@Suite struct LibraryHubTests {
    /// Approved cut: the tray lists every shot under the root, newest first, including shots already in folders.
    @Test func recentTrayScansFolderShotsNewestFirst() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bugs = root.appendingPathComponent("Bugs", isDirectory: true)
        try FileManager.default.createDirectory(at: bugs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let older = root.appendingPathComponent("Screenshot older.png")
        let newer = bugs.appendingPathComponent("Screenshot filed.png")
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: older)
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: newer)
        try FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-86_400)], ofItemAtPath: older.path)
        try FileManager.default.setAttributes([.creationDate: Date()], ofItemAtPath: newer.path)
        let found = LibraryIndex.scan(roots: [root], libraryRoot: root, saveFolder: root, usedDays: 3, untouchedDays: 14)
        #expect(found.map(\.url.lastPathComponent) == ["Screenshot filed.png", "Screenshot older.png"])
        #expect(found.contains { $0.folder == "Bugs" })
    }

    @Test func kindsComeFromTheFileType() {
        #expect(LibraryIndex.kind(of: URL(fileURLWithPath: "/x.gif")) == .gif)
        #expect(LibraryIndex.kind(of: URL(fileURLWithPath: "/x.MOV")) == .video)
        #expect(LibraryIndex.kind(of: URL(fileURLWithPath: "/x.heic")) == .still)
        #expect(LibraryIndex.kind(of: URL(fileURLWithPath: "/x.txt")) == nil)
    }

    /// Approved cut: a new shot stays loose in the inbox even when a topic folder already exists.
    @Test func aNewShotStaysInTheInbox() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let bugs = root.appendingPathComponent("Bugs", isDirectory: true)
        try FileManager.default.createDirectory(at: bugs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let shot = root.appendingPathComponent("Screenshot.png")
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: shot)
        let store = ShotStore()
        store.addCapture(shot, copyOnCapture: false)
        #expect(FileManager.default.fileExists(atPath: shot.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: bugs.path).isEmpty)
        #expect(store.shots.first?.url == shot)
    }

    @Test func folderPathsAreRelativeToTheLibrary() {
        let root = URL(fileURLWithPath: "/L")
        #expect(LibraryIndex.folderPath(of: URL(fileURLWithPath: "/L/a.png"), in: root) == nil)
        #expect(LibraryIndex.folderPath(of: URL(fileURLWithPath: "/L/Bugs/a.png"), in: root) == "Bugs")
    }
}
