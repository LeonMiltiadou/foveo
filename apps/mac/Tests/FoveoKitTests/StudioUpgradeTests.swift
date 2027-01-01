import AppKit
import SwiftUI
import Testing
@testable import FoveoKit

/// The Studio rail, Captures canvas and menu bar upgrade: filters, the Hub card, the featured card and the
/// agent line, as facts.
@MainActor
struct StudioUpgradeTests {
    private func item(_ name: String, _ kind: LibraryIndex.Item.Kind = .still, ago: TimeInterval = 60,
                      pins: Int = 0, kept: Bool = false, now: Date = Date()) -> LibraryIndex.Item {
        LibraryIndex.Item(url: URL(fileURLWithPath: "/tmp/\(name).\(kind == .video ? "mov" : "png")"), kind: kind,
                          created: now.addingTimeInterval(-ago), folder: nil, kept: kept, pinCount: pins)
    }

    @Test func libraryFiltersSplitScreenshotsVideosPinnedAndStarred() {
        let items = [item("a"), item("b", .video, pins: 2), item("c", pins: 1, kept: true), item("d", .gif)]
        func names(_ filter: LibraryFilter) -> [String] { items.filter { filter.matches($0, query: "") }.map(\.name) }
        #expect(LibraryFilter.pills == [.all, .screenshots, .videos, .pinned])
        #expect(names(.all) == ["a", "b", "c", "d"])
        #expect(names(.screenshots) == ["a", "c"])
        #expect(names(.videos) == ["b"])
        #expect(names(.pinned) == ["b", "c"])
        #expect(names(.starred) == ["c"])
        #expect(LibraryFilter.videos.count(in: items) == 1 && LibraryFilter.starred.count(in: items) == 1)
        #expect(LibraryFilter.videos.title == "Videos" && LibraryFilter.all.title == "Captures")
        #expect(!LibraryFilter.videos.matches(items[1], query: "nothing-like-it"))
    }

    @Test func capturesSubtitleCountsLiveStats() {
        let items = [item("a"), item("b", .video), item("c")]
        #expect(CaptureStats.line(items, open: 0) == "3 captures · 1 recording")
        #expect(CaptureStats.line([item("a")], open: 2) == "1 capture · 0 recordings · 2 with your agents")
    }

    @Test func capturesKnowTheBatchTheyWentOutIn() {
        let activity = InboxActivity()
        let key = Usage.receiptKey("#7", destination: activity.destination)
        var sent = item("sent")
        sent.receiptsByInbox = [key.inbox: [key.batch]]
        activity.recent = [BatchSummary(batchId: "#7", status: .read, readBy: "claude-code", readAt: nil, prompt: "p",
                                        pinCount: 1, createdAt: Date().ISO8601Format())]
        let found = CaptureStats.batches(for: [sent, item("other")], activity: activity)
        #expect(found.count == 1 && found[sent.url]?.batchId == "#7")
    }

    @Test func sourceBadgeUsesRealMetadataOnly() {
        var still = item("a")
        #expect(still.app == nil)
        still.sourceApp = "Safari"
        #expect(still.app == "Safari")
        #expect(item("b", .video).app == "Screen")
        #expect(SourceBadge.symbol(for: "Safari") == "safari")
        #expect(SourceBadge.symbol(for: "Google Chrome") == "globe")
    }

    @Test func hubCardSaysWhereAndWho() {
        let activity = InboxActivity()
        var hub = HubStatus(activity)
        #expect(hub.state == .setup && hub.title == "No agent yet" && hub.pill == "Connect an agent" && hub.agents.isEmpty)

        activity.online = true
        activity.clients = ["Claude Code", "Cursor"]
        activity.recent = [BatchSummary(batchId: "#2", status: .read, readBy: "cursor", readAt: nil, prompt: "p",
                                        pinCount: 1, createdAt: Date().ISO8601Format())]
        hub = HubStatus(activity)
        #expect(hub.state == .active && hub.title == "Hub active" && hub.place == "This Mac" && hub.pill == "Hub · This Mac")
        #expect(hub.agents == [.init(name: "Claude Code", reading: false), .init(name: "Cursor", reading: true)])

        activity.destination = "https://devbox.tail1234.ts.net"
        hub = HubStatus(activity)
        #expect(hub.state == .active && hub.place == "devbox · Tailscale" && hub.pill == "Hub · devbox")

        activity.online = false
        hub = HubStatus(activity)
        #expect(hub.state == .offline && hub.title == "Hub offline" && hub.agents.isEmpty)

        #expect(HubStatus.transport(for: "https://100.101.5.9:47832") == "Tailscale")
        #expect(HubStatus.transport(for: "https://studio.local:8443") == "Local network")
        #expect(HubStatus.transport(for: "https://ai.example.com") == nil)
    }

    @Test func versionComesFromTheBundle() throws {
        let folder = try TempFolder()
        let app = folder.url.appendingPathComponent("Probe.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let plist: NSDictionary = [
            "CFBundleShortVersionString": "0.2.0",
            "CFBundleVersion": "142",
            "FoveoGitCommit": "57b67ac",
            "CFBundleIdentifier": "probe.\(UUID().uuidString)",
        ]
        #expect(plist.write(to: app.appendingPathComponent("Info.plist"), atomically: true))
        let bundle = try #require(Bundle(url: folder.url.appendingPathComponent("Probe.app")))
        #expect(AppVersion.current(bundle) == "0.2.0")
        #expect(AppVersion.build(bundle) == "142")
        #expect(AppVersion.commit(bundle) == "57b67ac")
        #expect(AppVersion.display(bundle) == "0.2.0 (142 · 57b67ac)")
        #expect(AppVersion.format(version: "0.2.0", build: "142", commit: nil) == "0.2.0 (142)")
        #expect(AppVersion.format(version: "0.2.0", build: "142", commit: "57b67ac-dirty") == "0.2.0 (142 · 57b67ac-dirty)")
        #expect(AppVersion.format(version: "0.2.0", build: nil, commit: nil) == "0.2.0")
        #expect(AppVersion.format(version: nil, build: "142", commit: "57b67ac") == nil)
    }

    @Test func topOfTodayIsFeaturedOnlyWhenItEarnsIt() throws {
        // Midday, so every "minutes ago" capture is still Today whenever the suite runs.
        let now = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        func groups(_ items: [LibraryIndex.Item]) -> [CaptureGroups.Group] { CaptureGroups.make(items, now: now) }
        let video = item("rec", .video, ago: 10, now: now)
        let pinned = item("pinned", ago: 10, pins: 2, now: now)
        let plain = item("plain", ago: 10, now: now)
        let rest = [item("b", ago: 20, now: now), item("c", ago: 30, now: now)]
        #expect(LibraryGrid.featuredItem(in: groups([video] + rest))?.name == "rec")
        #expect(LibraryGrid.featuredItem(in: groups([pinned] + rest))?.name == "pinned")
        #expect(LibraryGrid.featuredItem(in: groups([plain] + rest)) == nil)
        #expect(LibraryGrid.featuredItem(in: groups([video, rest[0]])) == nil)
        #expect(LibraryGrid.featuredItem(in: groups([item("old", .video, ago: 3 * 86_400, now: now)] + rest)) == nil)
    }

    @Test func featuredCardSpansTwoByTwoAndTheRestFlowAround() throws {
        let tile = CGSize(width: 100, height: 80)
        #expect(LibraryGrid.featuredFrames(count: 5, columns: 2, tile: tile, spacing: 10) == nil)
        #expect(LibraryGrid.featuredFrames(count: 2, columns: 4, tile: tile, spacing: 10) == nil)
        let frames = try #require(LibraryGrid.featuredFrames(count: 6, columns: 4, tile: tile, spacing: 10))
        #expect(frames.count == 6)
        #expect(frames[0] == CGRect(x: 0, y: 0, width: 210, height: 170))
        #expect(frames[1].origin == CGPoint(x: 220, y: 0) && frames[2].origin == CGPoint(x: 330, y: 0))
        #expect(frames[3].origin == CGPoint(x: 220, y: 90) && frames[4].origin == CGPoint(x: 330, y: 90))
        #expect(frames[5].origin == CGPoint(x: 0, y: 180))
        for (i, a) in frames.enumerated() {
            for b in frames[(i + 1)...] { #expect(!a.intersects(b)) }
        }
    }

    @Test func cardButtonsKeepTheirClicks() {
        let size = CGSize(width: 220, height: LibraryTile.height(width: 220))
        let shotBottom = size.height - LibraryTile.padding - LibraryTile.metaHeight
        #expect(!LibraryTile.isControl(at: CGPoint(x: 110, y: 40), in: size), "The picture opens the capture")
        #expect(LibraryTile.isControl(at: CGPoint(x: 110, y: shotBottom - 12), in: size), "The hover bar")
        #expect(!LibraryTile.isControl(at: CGPoint(x: 60, y: shotBottom + 20), in: size), "The title opens it")
        #expect(LibraryTile.isControl(at: CGPoint(x: size.width - 14, y: shotBottom + 20), in: size), "The star")
    }

    @Test func menuBarAgentLineFollowsTheInbox() {
        let activity = InboxActivity()
        #expect(MenuBarPanel.agentLine(activity, items: []) == nil)
        func batch(_ id: String, _ status: BatchSummary.Status, reader: String? = nil) -> BatchSummary {
            BatchSummary(batchId: id, status: status, readBy: reader, readAt: nil, prompt: "p", pinCount: 1,
                         createdAt: Date().ISO8601Format(), title: "Billing flow bug")
        }
        activity.recent = [batch("#1", .resolved)]
        #expect(MenuBarPanel.agentLine(activity, items: []) == .caughtUp)
        activity.recent = [batch("#2", .queued), batch("#1", .resolved)]
        #expect(MenuBarPanel.agentLine(activity, items: []) == .open(1))
        activity.recent = [batch("#3", .read, reader: "claude-code"), batch("#2", .queued)]
        #expect(MenuBarPanel.agentLine(activity, items: []) == .open(2), "A kept read receipt isn't live once the Hub is gone")
        activity.online = true
        #expect(MenuBarPanel.agentLine(activity, items: []) == .reading(agent: "Claude Code", title: "Billing flow bug", open: 2))
        #expect(MenuBarPanel.recentCount == 4)
    }

    @Test func menuRecentKeepsTheIndexedBadgesForAShotStillOnTheStack() throws {
        Outside.makeInert()
        let folder = try TempFolder()
        var indexed = LibraryIndex.Item(url: try folder.file("shot.png"), kind: .still,
                                        created: Date(timeIntervalSince1970: 1), folder: nil, pinCount: 2)
        indexed.redactionCount = 1
        let store = ShotStore()
        store.add(indexed.url, created: .distantFuture)
        let recent = MenuBarPanel.recent([indexed], stack: store.shots)
        #expect(recent.count == 1)
        #expect(recent.first?.redactionCount == 1 && recent.first?.pinCount == 2)
    }

    @Test func statusPillsKeepEmeraldForResolved() {
        #expect(StatusPill.title(.queued) == "Open")
        #expect(StatusPill.title(.read, agent: "Claude Code") == "Reading · Claude Code")
        #expect(StatusPill.title(.resolved) == "Resolved")
    }

    @Test func recordingsCarryKeyframesPinsAndRedactions() throws {
        let folder = try TempFolder()
        let still = try folder.file("Screenshot.png")
        var markup = Markup(items: [Annotation(tool: .redact, points: [.zero, CGPoint(x: 20, y: 20)], color: .coral,
                                               width: StrokeSize.medium.width)])
        #expect(markup.save(for: still))
        let movie = folder.url.appendingPathComponent("Recording.mov")
        try Data().write(to: movie)
        var edits = VideoEdits()
        edits.frames = [.init(time: 0, reason: .start), .init(time: 2, reason: .change, included: false),
                        .init(time: 4, reason: .end)]
        edits.addPin(at: 2.0, x: 0.5, y: 0.5, note: "Here")
        edits.addRedaction(from: .zero, to: CGPoint(x: 0.2, y: 0.2))
        markup = Markup(video: edits)
        #expect(markup.save(for: movie))
        let items = LibraryIndex.scan(roots: [folder.url], libraryRoot: folder.url, saveFolder: folder.url,
                                      usedDays: 3, untouchedDays: 14)
        let shot = try #require(items.first { $0.kind == .still })
        let recording = try #require(items.first { $0.kind == .video })
        #expect(shot.redactionCount == 1 && shot.pinCount == 0)
        // The pinned frame is always sent, even when it was left out.
        #expect(recording.keyframes == [0, 2, 4] && recording.pinTimes == [2.0])
        #expect(recording.redactionCount == 1 && recording.pinCount == 1)
    }

    /// A recording with pins and keyframes beside it still gets a picture in the library.
    @Test func reviewedRecordingsKeepTheirThumbnail() async throws {
        let folder = try TempFolder()
        let movie = folder.url.appendingPathComponent("Reviewed.mov")
        try SyntheticMovie.make(movie, size: CGSize(width: 320, height: 200), fps: 10, duration: 1) { context, _ in
            context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        }
        var edits = VideoEdits()
        edits.addPin(at: 0.5, x: 0.5, y: 0.5, note: "Here")
        #expect(Markup(video: edits).save(for: movie))
        #expect(Export.url(for: movie) == nil, "Edits can't be drawn into a movie")
        #expect(await Thumbnails.image(for: movie) != nil)
    }

    @Test func railAndMenuBarRender() {
        let index = LibraryIndex()
        index.show([item("a"), item("b", .video, pins: 1)])
        let activity = InboxActivity()
        activity.online = true
        activity.clients = ["Claude Code", "Cursor", "Codex"]
        let rail = NSHostingView(rootView: StudioRail(index: index, state: StudioState(), activity: activity, version: "0.2.0")
            .frame(height: 720))
        #expect(rail.fittingSize.width == StudioRail.width)
        let card = NSHostingView(rootView: HubCard(status: HubStatus(activity)).frame(width: 198))
        #expect(card.fittingSize.height < 110, "Agent chips stay on one line")
        let menu = NSHostingView(rootView: MenuBarPanel(index: index, store: ShotStore(), activity: activity,
                                                        close: {}, send: { _ in }))
        #expect(menu.fittingSize.width == MenuBarPanel.width)
    }
}
