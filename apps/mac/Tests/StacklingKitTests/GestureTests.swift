import AppKit
import Foundation
import Testing
@testable import StacklingKit

/// A drag that ends on the stack keeps the shot, and the editor opens by double-click or Edit.
@MainActor
@Suite struct GestureTests {
    @Test func droppingTheShotsOwnURLOnTheStackLeavesIt() throws {
        let folder = try TempFolder()
        let store = ShotStore()
        let url = try folder.file("Screenshot a.png")
        #expect(store.add(url))
        let shot = try #require(store.shots.first)
        let view = DragSurfaceView()
        view.shot = shot
        view.onDropped = { operation in
            if operation.contains(.delete) {
                store.trash(shot)
            } else {
                store.dismiss(shot)
            }
        }

        view.finishDrag(operation: .copy, endedInsidePanel: true)
        #expect(store.shots.contains { $0.url == url })

        view.finishDrag(operation: [], endedInsidePanel: false)
        #expect(store.shots.contains { $0.url == url })

        view.finishDrag(operation: .copy, endedInsidePanel: false)
        #expect(!store.shots.contains { $0.url == url })
    }

    @Test func oneClickDoesNotOpenTheEditorButDoubleClickAndEditDo() throws {
        Outside.makeInert()
        let folder = try TempFolder()
        let url = try folder.file("Screenshot a.png")
        let shot = Shot(url: url)
        let view = DragSurfaceView()
        view.shot = shot
        view.onClick = { Actions.edit(shot) }
        let before = Outside.blocked.count

        click(view, count: 1)
        #expect(Outside.blocked.dropFirst(before).isEmpty)

        click(view, count: 2)
        #expect(Outside.blocked.dropFirst(before) == ["editor"])

        click(view, count: 3)
        #expect(Outside.blocked.dropFirst(before) == ["editor"])

        Actions.edit(shot)
        #expect(Outside.blocked.dropFirst(before) == ["editor", "editor"])
    }

    private func click(_ view: DragSurfaceView, count: Int) {
        let down = NSEvent.mouseEvent(
            with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: count, pressure: 1
        )!
        let up = NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, eventNumber: 1, clickCount: count, pressure: 1
        )!
        view.mouseDown(with: down)
        view.mouseUp(with: up)
    }
}

@Suite struct PreferenceFileTests {
    @Test func suiteDeletesItsPreferenceFile() throws {
        let before = TestPreferences.throwawayNames()
        let suite = try TestPreferences.make()
        suite.defaults.set(true, forKey: "probe")
        #expect(suite.defaults.synchronize())
        let file = URL(fileURLWithPath: suite.name + ".plist")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(!file.path.contains("/Library/Preferences/"))

        suite.remove()

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(TestPreferences.throwawayNames().subtracting(before).isEmpty)
        #expect(TestPreferences.isThrowaway("io.github.leonmiltiadou.stackling") == false)
    }
}
