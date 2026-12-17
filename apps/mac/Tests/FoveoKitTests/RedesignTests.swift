import AppKit
import SwiftUI
import Testing
@testable import FoveoKit

/// The shared design system, naming and the small workflow models behind the redesigned surfaces.
@MainActor
struct RedesignTests {
    private func hex(_ color: NSColor, _ name: NSAppearance.Name) throws -> Int {
        let appearance = try #require(NSAppearance(named: name))
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance { resolved = color.usingColorSpace(.sRGB) }
        let rgb = try #require(resolved)
        return [rgb.redComponent, rgb.greenComponent, rgb.blueComponent]
            .reduce(0) { ($0 << 8) + Int(($1 * 255).rounded()) }
    }

    @Test func themeColoursComeFromTheSharedTokens() throws {
        typealias T = FoveoThemeTokens
        let pairs: [(NSColor, T.Swatch, T.Swatch)] = [
            (FoveoTheme.background, T.Light.bg, T.Dark.bg),
            (FoveoTheme.surface, T.Light.surface, T.Dark.surface),
            (FoveoTheme.subtle, T.Light.subtle, T.Dark.subtle),
            (FoveoTheme.text, T.Light.ink, T.Dark.ink),
            (FoveoTheme.inverse, T.Light.onInk, T.Dark.onInk),
        ]
        for (color, light, dark) in pairs {
            #expect(try hex(color, .aqua) == light.hex)
            #expect(try hex(color, .darkAqua) == dark.hex)
        }
        // One accent, in both appearances, everywhere it is used.
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            #expect(try hex(FoveoTheme.focus, name) == 0xE0523C)
            #expect(try hex(NSColor(FoveoTheme.accent), name) == 0xE0523C)
            #expect(try hex(NSColor(FoveoTheme.pin), name) == 0xE0523C)
            #expect(try hex(NSColor(FoveoTheme.reading), name) == 0xE0523C)
            #expect(try hex(RGBA.coral.ns, name) == T.Brand.coral.hex)
            // Emerald only means Resolved / Done.
            #expect(try hex(NSColor(FoveoTheme.ready), name) == 0x2FA85A)
        }
        #expect(T.Pin.size == 24 && T.Pin.ringWidth == 2)
        #expect(PinBadge(number: 3).size == 24)
    }

    @Test func noTailwindBluesAndNoRetiredLabelsInTheApp() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(files.count > 20)
        // "AI Inbox", "Send to AI", "Studio" and "Open Studio" came back with the Studio rail and menu bar upgrade.
        let retired = ["Copy Prompt", "\"Read by", "Foveo Studio\"", "Connect AI"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for blue in ["2563EB", "3B82F6", "systemBlue", "Color.blue", ".foregroundStyle(.blue"] {
                #expect(!text.localizedCaseInsensitiveContains(blue), "\(blue) in \(file.lastPathComponent)")
            }
            for label in retired {
                #expect(!text.contains(label), "\(label) in \(file.lastPathComponent)")
            }
        }
    }

    @Test func statusWordsAreReadingAndResolved() {
        #expect([BatchSummary.Status.queued, .read, .resolved].map(\.title) == ["Queued", "Reading", "Resolved"])
        let activity = InboxActivity()
        #expect(activity.hubStatus == "Connect an agent")
        activity.online = true
        activity.clients = ["Cursor"]
        #expect(activity.hubStatus == "Hub active · This Mac")
        #expect(HotKeys.Key.pin.summary == "Capture & Pin")
    }

    @Test func sendPopoverSearchFindsThreadsByName() {
        let targets = (1...24).map { BridgeTarget(id: "t\($0)", name: $0 == 17 ? "Checkout polish" : "Thread \($0)") }
        #expect(SendPopover.filter(targets, query: "") == targets)
        #expect(SendPopover.filter(targets, query: "  ") == targets)
        #expect(SendPopover.filter(targets, query: "checkout").map(\.id) == ["t17"])
        #expect(SendPopover.filter(targets, query: "Thread 2").map(\.id) == ["t2", "t20", "t21", "t22", "t23", "t24"])
        #expect(SendPopover.filter(targets, query: "nothing like this").isEmpty)
    }

    @Test func browserLinksFollowTheHubThisMacUses() throws {
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        let defaults = preferences.defaults
        #expect(defaults.string(forKey: BrowserLink.key) == nil)
        #expect(BrowserLink.history(current: BridgeSettings.defaultURL, lastLink: nil) == .noLink)

        BrowserLink.record(hub: "https://Studio.example.ts.net/", defaults: defaults)
        let linkHub = defaults.string(forKey: BrowserLink.key)
        #expect(BrowserLink.history(current: "https://studio.example.ts.net", lastLink: linkHub) == .sameHub)
        #expect(BrowserLink.history(current: BridgeSettings.defaultURL, lastLink: linkHub) == .otherHub("studio"))
        #expect(BrowserLink.history(current: "https://studio.example.ts.net",
                                   lastLink: BridgeSettings.defaultURL) == .otherHub("This Mac"))

        #expect(BridgeControls.browserStatus(.noLink, hub: "This Mac") == "Pin live web pages into the same Inbox.")
        #expect(BridgeControls.browserStatus(.sameHub, hub: "studio").contains("Last pairing link was for studio"))
        #expect(BridgeControls.browserStatus(.otherHub("This Mac"), hub: "studio")
                == "Last link was for This Mac. Pair here to use studio.")
    }

    /// Recordings go to an agent as keyframes and open in Review; only GIFs stay file-only.
    @Test func recordingsSendAsKeyframesAndGIFsStayFiles() throws {
        let folder = try TempFolder()
        let still = LibraryIndex.Item(url: try folder.file("a.png"), kind: .still, created: Date(), folder: nil)
        let movie = LibraryIndex.Item(url: folder.url.appendingPathComponent("b.mov"), kind: .video,
                                      created: Date(), folder: nil)
        let gif = LibraryIndex.Item(url: folder.url.appendingPathComponent("c.gif"), kind: .gif, created: Date(), folder: nil)
        #expect(LibraryIndex.kind(of: movie.url) == .video)
        #expect(LibraryActions.canSend([still]))
        #expect(LibraryActions.canSend([movie]))
        #expect(LibraryActions.canSend([still, movie]))
        #expect(!LibraryActions.canSend([gif]))
        #expect(!LibraryActions.canSend([]))
        #expect(LibraryActions.openTitle(.video) == "Review")
    }

    @Test func cropIsKeptAsAnEditAndAppliedOnExport() throws {
        let size = CGSize(width: 400, height: 300)
        var markup = Markup()
        #expect(markup.content(in: size) == CGRect(origin: .zero, size: size))
        markup.crop = CGRect(x: 50, y: 40, width: 200, height: 120)
        #expect(markup.hasEditableMarks)
        #expect(markup.content(in: size) == CGRect(x: 50, y: 40, width: 200, height: 120))
        #expect(markup.exportOffset(imageSize: size) == CGPoint(x: -50, y: -40))
        // A crop that strays off the image is clipped to it.
        markup.crop = CGRect(x: 350, y: 250, width: 200, height: 200)
        #expect(markup.content(in: size) == CGRect(x: 350, y: 250, width: 50, height: 50))

        let context = try #require(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 0.9, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        let base = try #require(context.makeImage())
        markup.crop = CGRect(x: 50, y: 40, width: 200, height: 120)
        let rendered = try #require(MarkupRenderer.render(base: base, markup: markup))
        #expect(rendered.width == 200 && rendered.height == 120)

        // Pins move with the crop so their numbers still point at the same spot.
        markup.items = [Annotation(tool: .counter, points: [CGPoint(x: 120, y: 90)], color: .coral, width: 4,
                                   text: "Here", number: 1)]
        let flattened = try markup.afterFlattening(imageSize: size)
        #expect(flattened.pins.first?.points.first == CGPoint(x: 70, y: 50))
        #expect(Tool.crop.key == "c" && Tool.primary.contains(.crop))
    }

    @Test func captureHUDShowsOneLineHintPerMode() {
        #expect(CaptureOverlayView.hint(for: .area) == "Drag to select · Space for window · Esc to cancel")
        #expect(CaptureOverlayView.hint(for: .window) == "Click a window · ⌥ no shadow · Esc to cancel")
    }

    @Test func settingsOpensOnTheLastTab() throws {
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }
        #expect(StudioState(defaults: preferences.defaults).settingsSection == .general)
        preferences.defaults.set("bridge", forKey: DefaultsKey.settingsTab)
        #expect(StudioState(defaults: preferences.defaults).settingsSection == .connections)
        preferences.defaults.set("about", forKey: DefaultsKey.settingsTab)
        #expect(StudioState(defaults: preferences.defaults).settingsSection == .about)
        // Choosing a tab in Studio is what remembers it.
        let state = StudioState(defaults: preferences.defaults)
        state.navigate(.settings(.library))
        state.navigate(.captures(.all))
        #expect(StudioState(defaults: preferences.defaults).settingsSection == .library)
        #expect(state.settingsSection == .library)
        #expect(["hand.point.up.left", "gearshape"].allSatisfy { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil })
    }

    /// Renders the mark at 2x in the given appearance and returns its pixels.
    private func renderMark(size: CGFloat, dark: Bool) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: FoveoMark(size: size).environment(\.displayScale, 2))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: size, height: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        host.setFrameSize(CGSize(width: size, height: size))
        host.layoutSubtreeIfNeeded()
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }

    @Test func brandMarkIsTheDarkDockTileInBothAppearances() throws {
        let light = try renderMark(size: 64, dark: false)
        let dark = try renderMark(size: 64, dark: true)
        // A point inside the tile, clear of the brackets and pin: the charcoal fill, never an inverted light square.
        for rep in [light, dark] {
            let px = try #require(rep.colorAt(x: rep.pixelsWide / 2, y: Int(Double(rep.pixelsHigh) * 0.1))?.usingColorSpace(.sRGB))
            #expect(px.redComponent < 0.2 && px.greenComponent < 0.2 && px.blueComponent < 0.2)
        }
    }

    @Test func menuBarMarkIsACrispTemplate() {
        let mark = FoveoMark.menuBarTemplate()
        #expect(mark.isTemplate)
        #expect(mark.size == CGSize(width: 18, height: 18))
    }
}
