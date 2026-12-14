import AppKit
import Foundation
import Testing
@testable import FoveoKit

@MainActor @Suite struct UpdaterTests {
    @Test func infoPlistConfiguresSparkleFeedAndEdDSAKey() throws {
        let infoURL = DevApp.root.appendingPathComponent("Resources/Info.plist")
        let data = try Data(contentsOf: infoURL)
        let plist = try #require(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )

        #expect(plist["SUFeedURL"] as? String == "https://usefoveo.com/appcast.xml")

        let publicKey = try #require(plist["SUPublicEDKey"] as? String)
        #expect(!publicKey.isEmpty)
        let keyBytes = try #require(Data(base64Encoded: publicKey))
        #expect(keyBytes.count == 32, "Ed25519 public key must decode to 32 bytes")

        #expect(plist["SUEnableAutomaticChecks"] as? Bool == true)
        #expect(plist["SUScheduledCheckInterval"] as? Int == 86400)
    }

    @Test func updaterStaysInertWhenOutsideIsInert() {
        Outside.makeInert()
        let updater = Updater()
        #expect(updater.isInert)
        #expect(!updater.isActive)
        #expect(!updater.canCheckForUpdates)

        updater.start()
        #expect(!updater.isActive)

        let before = Outside.blocked.count
        updater.checkForUpdates()
        #expect(!updater.isActive)
        #expect(Array(Outside.blocked.dropFirst(before)) == ["updater"])

        updater.automaticallyChecksForUpdates = false
        #expect(!updater.automaticallyChecksForUpdates)
        updater.automaticallyChecksForUpdates = true
        #expect(updater.automaticallyChecksForUpdates)

        updater.automaticallyDownloadsUpdates = true
        #expect(updater.automaticallyDownloadsUpdates)
    }

    @Test func menusIncludeCheckForUpdatesItem() throws {
        let folder = try TempFolder()
        let store = ShotStore()
        store.add(try folder.file("Screenshot.png"))
        let status = StatusMenu(store: store)
        let menu = NSMenu()
        status.menuNeedsUpdate(menu)
        let titles = menu.items.map { $0.attributedTitle?.string ?? $0.title }
        #expect(titles.contains("Check for Updates…"))

        let item = MainMenu.checkForUpdatesItem(updater: Updater(inert: true))
        #expect(item.title == "Check for Updates…")
        #expect(item.isEnabled)
    }

    @Test func launchPlanIncludesUpdaterOnlyOutsideDev() {
        #expect(LaunchStep.touchesTheMac.contains(.updater))
        #expect(!LaunchStep.plan(dev: true).contains(.updater))
        #expect(LaunchStep.plan(dev: false).contains(.updater))
    }

    @Test func initialAppcastXmlIsValidRssWithSparkleNamespace() throws {
        let repoRoot = DevApp.root.deletingLastPathComponent().deletingLastPathComponent()
        let appcastURL = repoRoot.appendingPathComponent("apps/web/public/appcast.xml")
        let xml = try XMLDocument(contentsOf: appcastURL, options: [])
        let root = try #require(xml.rootElement())
        #expect(root.name == "rss")
        #expect(root.attribute(forName: "version")?.stringValue == "2.0")
        let channelLink = try root.nodes(forXPath: "/rss/channel/link").first?.stringValue
        #expect(channelLink == "https://usefoveo.com")
    }
}
