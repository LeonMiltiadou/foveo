import AppKit
import SwiftUI
import Testing
@testable import FoveoKit

private struct EnrichedHubHarness {
    let folder: TempFolder
    let hub: LocalHub
    let url: URL
    let client: BridgeClient

    init() async throws {
        folder = try TempFolder()
        hub = LocalHub(directory: folder.url.appendingPathComponent(".foveo"))
        url = try await hub.start()
        client = try BridgeClient(url: url, manualToken: "", config: hub.store.config)
    }

    func rawPost(_ path: String, _ payload: JSONObject, origin: String? = nil, status: Int = 200) async throws -> JSONObject {
        var req = URLRequest(url: url.appendingPathComponent(path), timeoutInterval: 5)
        req.httpMethod = "POST"
        req.setValue(client.token, forHTTPHeaderField: "X-Foveo-Token")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let origin { req.setValue(origin, forHTTPHeaderField: "Origin") }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await BridgeClient.session.data(for: req)
        try #require((response as? HTTPURLResponse)?.statusCode == status)
        return (try? JSONSerialization.jsonObject(with: data) as? JSONObject) ?? [:]
    }
}

@MainActor
struct InboxSplitInspectorTests {
    private func renderSyntheticBrowserPNG(headline: String, accent: Color) throws -> (Data, NSImage) {
        let view = VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Circle().fill(Color.red.opacity(0.75)).frame(width: 9, height: 9)
                Circle().fill(Color.orange.opacity(0.75)).frame(width: 9, height: 9)
                Circle().fill(Color.green.opacity(0.75)).frame(width: 9, height: 9)
                Text("foveo-ten.vercel.app/pricing")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 8)
                Spacer()
            }
            Divider()
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(headline)
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(Color(white: 0.12))
                    Text("Point, pin, and send visual notes straight from your browser or Mac to any AI coding agent.")
                        .font(.system(size: 14))
                        .foregroundStyle(Color(white: 0.38))
                    HStack(spacing: 12) {
                        ZStack(alignment: .topTrailing) {
                            Text("Download for Mac")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 8))
                            Text("1")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(Color(nsColor: RGBA.coral.ns)))
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                .offset(x: 8, y: -8)
                        }
                        ZStack(alignment: .topTrailing) {
                            Text("Install Chrome Extension")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Color(white: 0.16))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(Color(white: 0.94), in: RoundedRectangle(cornerRadius: 8))
                            Text("2")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(Color(nsColor: RGBA.coral.ns)))
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                .offset(x: 8, y: -8)
                        }
                    }
                    .padding(.top, 4)
                }
                Spacer()
                RoundedRectangle(cornerRadius: 12)
                    .fill(accent.opacity(0.16))
                    .frame(width: 210, height: 150)
                    .overlay(
                        VStack(spacing: 8) {
                            Image(systemName: "sparkles.rectangle.stack")
                                .font(.system(size: 28))
                                .foregroundStyle(accent)
                            Text("Live Bridge Preview")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Color(white: 0.2))
                        }
                    )
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(width: 720, height: 420)
        .background(Color.white)
        .environment(\.colorScheme, .light)

        let host = NSHostingView(rootView: view)
        let size = CGSize(width: 720, height: 420)
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let image = try #require(NSImage(data: png))
        return (png, image)
    }

    private func makeMacCapture(in folder: TempFolder, name: String, app: String, notes: [String]) throws -> Shot {
        let view = VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(app).font(.system(size: 14, weight: .semibold))
                Spacer()
                Text("v0.4.2").font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
            }
            Divider()
            Text(name).font(.system(size: 24, weight: .bold))
            HStack(spacing: 14) {
                ForEach(0..<3, id: \.self) { col in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(["Latency", "Throughput", "Active Peers"][col])
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(["14 ms", "98.4%", "4 online"][col])
                            .font(.system(size: 22, weight: .semibold, design: .rounded))
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(red: 0.94, green: 0.95, blue: 0.97), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            Spacer()
        }
        .padding(24)
        .frame(width: 720, height: 420)
        .background(Color.white)
        .environment(\.colorScheme, .light)

        let host = NSHostingView(rootView: view)
        let size = CGSize(width: 720, height: 420)
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width * 2),
            pixelsHigh: Int(size.height * 2),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        let url = folder.url.appendingPathComponent(name + ".png")
        try ImageFile.writePNG(try #require(rep.cgImage), to: url, pixelScale: 2)
        Usage.noteSource(CaptureSource(app: app, window: name), for: url)
        if !notes.isEmpty {
            let items = notes.enumerated().map { idx, note in
                Annotation(
                    tool: .counter,
                    points: [CGPoint(x: CGFloat(180 + idx * 210) * 2, y: CGFloat(230) * 2)],
                    color: .coral,
                    width: 8,
                    text: note,
                    number: idx + 1
                )
            }
            #expect(Markup(items: items).save(for: url))
        }
        return Shot(url: url)
    }

    @Test func batchSummaryDecodesBothLegacyMinimalAndEnrichedPayloads() throws {
        let legacyJSON = Data(#"""
        [
          {
            "batchId": "#4",
            "status": "queued",
            "readBy": null,
            "readAt": null,
            "prompt": "Check Foveo batch #4 (get_pins).",
            "pinCount": 2,
            "createdAt": "2026-12-14T08:00:00Z"
          }
        ]
        """#.utf8)
        let legacy = try JSONDecoder().decode([BatchSummary].self, from: legacyJSON)
        #expect(legacy.count == 1)
        #expect(legacy[0].batchId == "#4")
        #expect(legacy[0].status == .queued)
        #expect(legacy[0].source == nil)
        #expect(legacy[0].sourceLabel == nil)
        #expect(legacy[0].pageUrl == nil)
        #expect(legacy[0].pins == nil)
        #expect(legacy[0].hasThumbnail == nil)

        let enrichedJSON = Data(#"""
        [
          {
            "batchId": "#12",
            "status": "read",
            "readBy": "gemini-cli",
            "readAt": "2026-12-14T08:12:00.250Z",
            "prompt": "Check Foveo batch #12 (get_pins).",
            "pinCount": 2,
            "createdAt": "2026-12-14T08:10:00.000Z",
            "title": "Foveo Pricing",
            "source": "browser",
            "sourceLabel": "foveo-ten.vercel.app/pricing",
            "pageUrl": "https://foveo-ten.vercel.app/pricing",
            "note": "Check CTA alignment on retina displays.",
            "targetName": "Web Polish",
            "resolvedAt": null,
            "hasThumbnail": true,
            "pins": [
              { "id": "pin_1", "number": 1, "note": "Align primary CTA baseline with secondary button", "status": "open" },
              { "id": "pin_2", "number": 2, "note": "Reduce horizontal gap to 10px", "status": "resolved" }
            ]
          }
        ]
        """#.utf8)
        let enriched = try JSONDecoder().decode([BatchSummary].self, from: enrichedJSON)
        let batch = try #require(enriched.first)
        #expect(batch.batchId == "#12")
        #expect(batch.label == "Reading")
        #expect(batch.reader == "Gemini")
        #expect(batch.source == "browser")
        #expect(batch.sourceLabel == "foveo-ten.vercel.app/pricing")
        #expect(batch.pageUrl == "https://foveo-ten.vercel.app/pricing")
        #expect(batch.note == "Check CTA alignment on retina displays.")
        #expect(batch.targetName == "Web Polish")
        #expect(batch.hasThumbnail == true)
        #expect(batch.pins?.count == 2)
        #expect(batch.pins?.first?.note == "Align primary CTA baseline with secondary button")
        #expect(batch.createdDate != nil && batch.readDate != nil)
    }

    @Test func localHubEnrichedBatchesThumbnailResolveReopenAndClearResolved() async throws {
        Outside.makeInert()
        let harness = try await EnrichedHubHarness()
        defer { harness.hub.stop() }

        let macShot = try makeMacCapture(
            in: harness.folder,
            name: "Studio Layout",
            app: "Foveo",
            notes: ["Tighten sidebar vertical rhythm"]
        )
        let target = BridgeTarget(id: "mac-thread", name: "Mac Polish")
        let desktopBatch = try DesktopBatch([.init(macShot)], note: "Verify compact 900x510 too", target: target)
        let macReceipt = try await harness.client.send(desktopBatch)
        #expect(macReceipt.batchId == "#1")

        let (browserPNG, _) = try renderSyntheticBrowserPNG(headline: "Visual feedback for AI", accent: .blue)
        let browserPayload: JSONObject = [
            "source": "browser",
            "url": "https://foveo-ten.vercel.app/pricing",
            "title": "Foveo — Pricing",
            "viewport": ["width": 1440, "height": 900, "dpr": 2],
            "screenshotDataUrl": "data:image/png;base64," + browserPNG.base64EncodedString(),
            "pins": [
                ["number": 1, "note": "Make primary CTA button full-contrast", "element": ["selector": "button.cta"]],
                ["number": 2, "note": "Tighten Chrome badge padding", "element": ["selector": "button.secondary"]],
            ] as [JSONObject],
        ]
        _ = try await harness.rawPost("pins", browserPayload, origin: "chrome-extension://foveotest", status: 201)

        let batches = try await harness.client.batches()
        #expect(batches.map(\.batchId) == ["#2", "#1"])

        let browserSummary = batches[0]
        #expect(browserSummary.source == "browser")
        #expect(browserSummary.sourceLabel == "foveo-ten.vercel.app/pricing")
        #expect(browserSummary.pageUrl == "https://foveo-ten.vercel.app/pricing")
        #expect(browserSummary.hasThumbnail == true)
        #expect(browserSummary.pinCount == 2)
        #expect(browserSummary.pins?.map(\.note) == [
            "Make primary CTA button full-contrast",
            "Tighten Chrome badge padding",
        ])

        let macSummary = batches[1]
        #expect(macSummary.source == "desktop")
        #expect(macSummary.sourceLabel == "Foveo")
        #expect(macSummary.pageUrl == nil)
        #expect(macSummary.note == "Verify compact 900x510 too")
        #expect(macSummary.targetName == "Mac Polish")
        #expect(macSummary.hasThumbnail == true)
        #expect(macSummary.pins?.map(\.note) == ["Tighten sidebar vertical rhythm"])

        let fetchedBrowserPNG = try await harness.client.thumbnailData(for: "#2")
        #expect(fetchedBrowserPNG == browserPNG)
        await #expect(throws: BridgeError.rejected) {
            _ = try await harness.client.thumbnailData(for: "#999")
        }

        let activity = InboxActivity()
        activity.destination = harness.url.absoluteString
        activity.clientProvider = { harness.client }
        await activity.refreshNow()
        #expect(activity.openCount == 2 && activity.resolvedCount == 0)

        let cachedImg = await activity.loadThumbnail(for: browserSummary)
        #expect(cachedImg != nil)
        #expect(activity.cachedThumbnail(for: "#2") === cachedImg)

        try await activity.resolveBatch("#2")
        #expect(activity.openCount == 1 && activity.resolvedCount == 1)
        let resolvedTwo = try #require(activity.recent.first { $0.batchId == "#2" })
        #expect(resolvedTwo.status == .resolved && resolvedTwo.resolvedAt != nil)
        #expect(resolvedTwo.pins?.allSatisfy { $0.status == "resolved" } == true)

        try await activity.reopenBatch("#2")
        #expect(activity.openCount == 2 && activity.resolvedCount == 0)
        let reopenedTwo = try #require(activity.recent.first { $0.batchId == "#2" })
        #expect(reopenedTwo.status == .queued && reopenedTwo.resolvedAt == nil)
        #expect(reopenedTwo.pins?.allSatisfy { $0.status == "open" } == true)

        let capturesDir = harness.hub.store.directory.appendingPathComponent("captures")
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: capturesDir.path).filter { $0.hasSuffix(".png") }
        #expect(filesBefore.count == 2)

        try await activity.resolveBatch("#1")
        #expect(activity.resolvedCount == 1 && activity.openCount == 1)
        try await activity.clearResolvedBatches()
        #expect(activity.recent.map(\.batchId) == ["#2"])
        let filesAfter = try FileManager.default.contentsOfDirectory(atPath: capturesDir.path).filter { $0.hasSuffix(".png") }
        #expect(filesAfter.count == 1)
        #expect(try await harness.client.thumbnailData(for: "#2") == browserPNG)
    }

    @Test func sevenDayRetentionAutoPrunesOldResolvedAndAutoArchivesStaleOpenBatches() throws {
        let folder = try TempFolder()
        let store = LocalInboxStore(directory: folder.url.appendingPathComponent(".foveo"))
        _ = try store.prepare()

        let shot = try makeMacCapture(in: folder, name: "Retention Shot", app: "Preview", notes: ["Check contrast"])
        let desktop = try DesktopBatch([.init(shot)], note: "")
        let frame = ["screenshotDataUrl": desktop.captures[0].screenshotDataUrl]

        for i in 1...4 {
            let reply = try store.submit([
                "source": "desktop",
                "appName": "Preview",
                "windowTitle": "Batch \(i)",
                "captures": [frame],
                "pins": [["number": 1, "note": "Note \(i)"]] as [JSONObject],
            ])
            #expect(reply.string("batchId") == "#\(i)")
        }

        let now = Date()
        let nineDaysAgo = now.addingTimeInterval(-9 * 86_400).ISO8601Format()
        let tenDaysAgo = now.addingTimeInterval(-10 * 86_400).ISO8601Format()
        let threeDaysAgo = now.addingTimeInterval(-3 * 86_400).ISO8601Format()
        let twoDaysAgo = now.addingTimeInterval(-2 * 86_400).ISO8601Format()

        let storeFile = store.directory.appendingPathComponent("store.json")
        var raw = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: storeFile)) as? JSONObject)
        var batches = try #require(raw["batches"] as? [String: JSONObject])
        var pins = try #require(raw["pins"] as? [JSONObject])

        batches["#1"]?["createdAt"] = tenDaysAgo
        batches["#1"]?["resolvedAt"] = nineDaysAgo
        batches["#2"]?["createdAt"] = nineDaysAgo
        batches["#2"]?["resolvedAt"] = threeDaysAgo
        batches["#3"]?["createdAt"] = tenDaysAgo
        batches["#4"]?["createdAt"] = tenDaysAgo
        batches["#4"]?["readAt"] = twoDaysAgo
        batches["#4"]?["readBy"] = "claude-code"

        for i in pins.indices {
            switch pins[i].string("batchId") {
            case "#1":
                pins[i]["createdAt"] = tenDaysAgo
                pins[i]["status"] = "resolved"
                pins[i]["resolvedAt"] = nineDaysAgo
            case "#2":
                pins[i]["createdAt"] = nineDaysAgo
                pins[i]["status"] = "resolved"
                pins[i]["resolvedAt"] = threeDaysAgo
            case "#3", "#4":
                pins[i]["createdAt"] = tenDaysAgo
            default:
                break
            }
        }
        raw["batches"] = batches
        raw["pins"] = pins
        try JSONSerialization.data(withJSONObject: raw).write(to: storeFile)

        let capturesDir = store.directory.appendingPathComponent("captures")
        #expect(try FileManager.default.contentsOfDirectory(atPath: capturesDir.path).filter { $0.hasSuffix(".png") }.count == 4)

        let maintained = try store.read(now: now)
        let summaries = try JSONDecoder().decode(
            [BatchSummary].self,
            from: JSONSerialization.data(withJSONObject: maintained.summaries)
        )
        #expect(summaries.map(\.batchId) == ["#4", "#3", "#2"])

        let byID = Dictionary(uniqueKeysWithValues: summaries.map { ($0.batchId, $0) })
        #expect(byID["#1"] == nil)
        #expect(byID["#2"]?.status == .resolved)
        #expect(byID["#3"]?.status == .resolved && byID["#3"]?.resolvedAt != nil)
        #expect(byID["#4"]?.status == .read)
        #expect(try FileManager.default.contentsOfDirectory(atPath: capturesDir.path).filter { $0.hasSuffix(".png") }.count == 3)
        #expect(try store.thumbnailData(for: "#1", now: now) == nil)
        #expect(try store.thumbnailData(for: "#3", now: now) != nil)
    }

    @Test func splitInspectorStatusFilteringHeadlinesGroupingAndActions() throws {
        let folder = try TempFolder()
        let shot = try makeMacCapture(in: folder, name: "Screenshot 2026-12-14 at 09.15.22", app: "Foveo", notes: [])
        Usage.used(shot.url, how: "send-to-ai", receipt: Usage.receiptKey("#3", destination: "https://studio.example.ts.net"))
        let items = LibraryIndex.scan(roots: [folder.url], libraryRoot: folder.url, saveFolder: folder.url,
                                      usedDays: 3, untouchedDays: 14)

        let activity = InboxActivity()
        activity.destination = "https://studio.example.ts.net"
        activity.online = true
        activity.clients = []
        #expect(StudioInbox.statusLine(for: activity).ready == true)
        #expect(StudioInbox.statusLine(for: activity).text == "Hub active · studio")

        activity.online = false
        #expect(StudioInbox.statusLine(for: activity).ready == false)
        #expect(StudioInbox.statusLine(for: activity).text == "Hub offline · studio")

        activity.destination = BridgeSettings.defaultURL
        activity.online = true
        activity.clients = []
        #expect(StudioInbox.statusLine(for: activity).ready == false)
        #expect(StudioInbox.statusLine(for: activity).text == "Connect an agent")

        activity.clients = ["Cursor"]
        #expect(StudioInbox.statusLine(for: activity).ready == true)
        #expect(StudioInbox.statusLine(for: activity).text == "Hub active · Cursor")

        activity.destination = "https://studio.example.ts.net"
        let now = Date()
        let yesterday = now.addingTimeInterval(-86_400)
        let fourDaysAgo = now.addingTimeInterval(-4 * 86_400)

        let fromPin = BatchSummary(
            batchId: "#5", status: .queued, readBy: nil, readAt: nil,
            prompt: "p", pinCount: 2, createdAt: now.ISO8601Format(),
            title: "Ignored Title", source: "browser", sourceLabel: "foveo-ten.vercel.app",
            pageUrl: "https://foveo-ten.vercel.app", note: "Ignored batch note", targetName: "Frontend",
            pins: [
                BatchPin(id: "p1", number: 1, note: "   ", status: "open"),
                BatchPin(id: "p2", number: 2, note: "Fix hero button kerning", status: "open"),
            ]
        )
        #expect(StudioInbox.headline(for: fromPin, captures: []) == "Fix hero button kerning")

        let fromBatchNote = BatchSummary(
            batchId: "#4", status: .read, readBy: "geminicli", readAt: yesterday.ISO8601Format(),
            prompt: "p", pinCount: 0, createdAt: yesterday.ISO8601Format(),
            title: "Ignored Title", source: "desktop", sourceLabel: "Dia",
            note: "Compare dark mode border tokens"
        )
        #expect(StudioInbox.headline(for: fromBatchNote, captures: []) == "Compare dark mode border tokens")

        let fromTitle = BatchSummary(
            batchId: "#3", status: .queued, readBy: nil, readAt: nil,
            prompt: "p", pinCount: 0, createdAt: fourDaysAgo.ISO8601Format(),
            title: "System Preferences Window", source: "desktop"
        )
        let macCaptures = activity.captures(for: fromTitle, in: items)
        #expect(macCaptures.count == 1)
        #expect(StudioInbox.headline(for: fromTitle, captures: macCaptures) == "System Preferences Window")

        var fromShortName = fromTitle
        fromShortName.title = nil
        #expect(StudioInbox.headline(for: fromShortName, captures: macCaptures) == "Screenshot 09.15.22")

        let fallbackBatch = BatchSummary(
            batchId: "#2", status: .resolved, readBy: nil, readAt: nil,
            prompt: "p", pinCount: 0, createdAt: fourDaysAgo.ISO8601Format()
        )
        #expect(StudioInbox.headline(for: fallbackBatch, captures: []) == "Batch #2")

        activity.recent = [fromPin, fromBatchNote, fromShortName, fallbackBatch]
        let openAll = StudioInbox.filterBatches(activity.recent, items: items, activity: activity, filter: .open, query: "")
        #expect(openAll.map(\.batchId) == ["#5", "#4", "#3"])
        let resolvedAll = StudioInbox.filterBatches(activity.recent, items: items, activity: activity, filter: .resolved, query: "")
        #expect(resolvedAll.map(\.batchId) == ["#2"])

        #expect(StudioInbox.filterBatches(activity.recent, items: items, activity: activity, filter: .open, query: "kerning").map(\.batchId) == ["#5"])
        #expect(StudioInbox.filterBatches(activity.recent, items: items, activity: activity, filter: .open, query: "vercel.app").map(\.batchId) == ["#5"])
        #expect(StudioInbox.filterBatches(activity.recent, items: items, activity: activity, filter: .open, query: "Frontend").map(\.batchId) == ["#5"])
        #expect(StudioInbox.filterBatches(activity.recent, items: items, activity: activity, filter: .open, query: "Dia").map(\.batchId) == ["#4"])
        #expect(StudioInbox.filterBatches(activity.recent, items: items, activity: activity, filter: .open, query: "09.15.22").map(\.batchId) == ["#3"])

        let grouped = StudioInbox.groupedSections(openAll, now: now)
        #expect(grouped.showHeaders)
        #expect(grouped.sections.map(\.bucket) == [.today, .yesterday, .earlier])
        #expect(grouped.sections.map { $0.batches.map(\.batchId) } == [["#5"], ["#4"], ["#3"]])

        let singleDay = StudioInbox.groupedSections([fromPin], now: now)
        #expect(!singleDay.showHeaders)

        let browserInsp = StudioInbox.inspectorActions(for: fromPin, captures: [])
        #expect(!browserInsp.isMacCapture && !browserInsp.hasSendAgain && browserInsp.hasCopyPrompt)
        // A browser batch whose image is still on the Hub can be sent again from here.
        var storedImage = fromPin
        storedImage.hasThumbnail = true
        #expect(StudioInbox.inspectorActions(for: storedImage, captures: []).hasSendAgain)
        #expect(StudioInbox.canSendAgain(storedImage, captures: []))
        #expect(!StudioInbox.canSendAgain(fromPin, captures: []))
        #expect(browserInsp.openPageURL?.absoluteString == "https://foveo-ten.vercel.app")
        #expect(browserInsp.canMarkDone && !browserInsp.canReopen)

        var badScheme = fromPin
        badScheme.pageUrl = "javascript:alert(1)"
        #expect(StudioInbox.inspectorActions(for: badScheme, captures: []).openPageURL == nil)

        let macInsp = StudioInbox.inspectorActions(for: fromShortName, captures: macCaptures)
        #expect(macInsp.isMacCapture && macInsp.hasSendAgain && macInsp.hasOpenInEditor && macInsp.openPageURL == nil)

        let resolvedInsp = StudioInbox.inspectorActions(for: fallbackBatch, captures: [])
        #expect(!resolvedInsp.canMarkDone && resolvedInsp.canReopen)
    }

    @Test func renderSplitInspectorVisualProofs() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["FOVEO_INBOX_PROOFS"] else { return }
        Outside.makeInert()
        let folder = try TempFolder()
        let preferences = try TestPreferences.make()
        defer { preferences.remove() }

        let macShotOne = try makeMacCapture(
            in: folder,
            name: "Foveo Metrics Panel",
            app: "Foveo",
            notes: [
                "Align the Latency card baseline with Throughput.",
                "Use warm graphite surface fill in dark mode.",
            ]
        )
        let macShotTwo = try makeMacCapture(
            in: folder,
            name: "Settings Connections Card",
            app: "Foveo",
            notes: ["Keep Tailscale peer status pill quiet green."]
        )
        Usage.setKeep(macShotOne.url, true)
        let remoteAddress = "https://studio.example.ts.net"
        Usage.used(macShotOne.url, how: "send-to-ai", receipt: Usage.receiptKey("#14", destination: remoteAddress))
        Usage.used(macShotTwo.url, how: "send-to-ai", receipt: Usage.receiptKey("#12", destination: remoteAddress))

        let scanned = LibraryIndex.scan(
            roots: [folder.url],
            libraryRoot: folder.url,
            saveFolder: folder.url,
            usedDays: 3,
            untouchedDays: 14
        )
        let index = LibraryIndex()
        index.show(scanned)

        let (_, browserImage) = try renderSyntheticBrowserPNG(headline: "Visual feedback for AI", accent: .blue)
        let (_, resolvedBrowserImage) = try renderSyntheticBrowserPNG(headline: "Pair Browser in Foveo", accent: .green)

        let now = Date()
        let tenMinsAgo = now.addingTimeInterval(-600)
        let yesterday = now.addingTimeInterval(-86_400)
        let twoDaysAgo = now.addingTimeInterval(-2 * 86_400)

        let openBrowserBatch = BatchSummary(
            batchId: "#15",
            status: .read,
            readBy: "geminicli",
            readAt: now.addingTimeInterval(-180).ISO8601Format(),
            prompt: "Check Foveo batch #15 (get_pins).",
            pinCount: 2,
            createdAt: tenMinsAgo.ISO8601Format(),
            title: "Foveo — Pricing",
            source: "browser",
            sourceLabel: "Chrome · usefoveo.com/pricing",
            pageUrl: "https://usefoveo.com/pricing",
            note: "Check primary CTA alignment and Chrome badge spacing at 2x Retina.",
            targetName: "Web Polish",
            hasThumbnail: true,
            pins: [
                BatchPin(id: "p1", number: 1, note: "Make primary Download for Mac button full ink contrast.", status: "open"),
                BatchPin(id: "p2", number: 2, note: "Tighten horizontal gap before Chrome Extension CTA to 10pt.", status: "open"),
            ]
        )

        let openMacBatch = BatchSummary(
            batchId: "#14",
            status: .queued,
            readBy: nil,
            readAt: nil,
            prompt: "Check Foveo batch #14 (get_pins).",
            pinCount: 2,
            createdAt: yesterday.ISO8601Format(),
            title: "Foveo Metrics Panel",
            source: "desktop",
            sourceLabel: "Foveo",
            note: nil,
            targetName: "Mac Studio UX",
            hasThumbnail: true,
            pins: [
                BatchPin(id: "p3", number: 1, note: "Align the Latency card baseline with Throughput.", status: "open"),
                BatchPin(id: "p4", number: 2, note: "Use warm graphite surface fill in dark mode.", status: "open"),
            ]
        )

        let resolvedBrowserBatch = BatchSummary(
            batchId: "#13",
            status: .resolved,
            readBy: "claudecode",
            readAt: yesterday.addingTimeInterval(-1800).ISO8601Format(),
            prompt: "Check Foveo batch #13 (get_pins).",
            pinCount: 1,
            createdAt: yesterday.addingTimeInterval(-3600).ISO8601Format(),
            title: "Pair Browser in Foveo",
            source: "browser",
            sourceLabel: "Chrome · usefoveo.com/pair",
            pageUrl: "https://usefoveo.com/pair",
            resolvedAt: yesterday.addingTimeInterval(-900).ISO8601Format(),
            hasThumbnail: true,
            pins: [
                BatchPin(id: "p5", number: 1, note: "Auto-close pairing tab notice once extension redeems token.", status: "resolved"),
            ]
        )

        let resolvedMacBatch = BatchSummary(
            batchId: "#12",
            status: .resolved,
            readBy: "cursor",
            readAt: twoDaysAgo.addingTimeInterval(600).ISO8601Format(),
            prompt: "Check Foveo batch #12 (get_pins).",
            pinCount: 1,
            createdAt: twoDaysAgo.ISO8601Format(),
            title: "Settings Connections Card",
            source: "desktop",
            sourceLabel: "Foveo",
            resolvedAt: twoDaysAgo.addingTimeInterval(1800).ISO8601Format(),
            hasThumbnail: true,
            pins: [
                BatchPin(id: "p6", number: 1, note: "Keep Tailscale peer status pill quiet green.", status: "resolved"),
            ]
        )

        let activity = InboxActivity()
        activity.destination = remoteAddress
        activity.online = true
        activity.clients = []
        activity.recent = [openBrowserBatch, openMacBatch, resolvedBrowserBatch, resolvedMacBatch]
        activity.cacheThumbnail(browserImage, for: "#15")
        activity.cacheThumbnail(resolvedBrowserImage, for: "#13")

        let setup = BridgeSetup(saved: remoteAddress)
        setup.connected = true
        let state = StudioState(defaults: preferences.defaults)

        func snapshot(_ name: String, size: CGSize) async throws {
            for dark in [false, true] {
                let view = StudioView(index: index, state: state, activity: activity, setup: setup)
                    .frame(width: size.width, height: size.height)
                    .environment(\.displayScale, 2)
                    .environment(\.controlActiveState, .key)
                let host = NSHostingView(rootView: view)
                let window = NSWindow(
                    contentRect: CGRect(origin: .zero, size: size),
                    styleMask: .borderless,
                    backing: .buffered,
                    defer: false
                )
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = host
                defer { window.contentView = nil }
                host.setFrameSize(size)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(260))
                host.layoutSubtreeIfNeeded()
                let rep = try #require(NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: Int(size.width * 2),
                    pixelsHigh: Int(size.height * 2),
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                ))
                rep.size = size
                host.cacheDisplay(in: host.bounds, to: rep)
                let png = try #require(rep.representation(using: .png, properties: [:]))
                let dir = URL(fileURLWithPath: outputDir).appendingPathComponent(dark ? "dark" : "light")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try png.write(to: dir.appendingPathComponent(name + ".png"))
            }
        }

        let standard = CGSize(width: 1120, height: 720)
        let compact = CGSize(width: 900, height: 510)

        state.navigate(.inbox)
        state.inboxFilter = .open
        state.inboxSelectedID = "#15"
        try await snapshot("inbox-open-browser-1120x720", size: standard)
        try await snapshot("inbox-open-browser-900x510", size: compact)

        state.inboxSelectedID = "#14"
        try await snapshot("inbox-open-mac-1120x720", size: standard)
        try await snapshot("inbox-open-mac-900x510", size: compact)

        state.inboxFilter = .resolved
        state.inboxSelectedID = "#13"
        try await snapshot("inbox-resolved-1120x720", size: standard)
        try await snapshot("inbox-resolved-900x510", size: compact)

        activity.recent = [resolvedBrowserBatch, resolvedMacBatch]
        state.inboxFilter = .open
        state.inboxSelectedID = nil
        try await snapshot("inbox-empty-open-1120x720", size: standard)
        try await snapshot("inbox-empty-open-900x510", size: compact)

        state.navigate(.captures(.all))
        try await snapshot("captures-all-starred-1120x720", size: standard)
        try await snapshot("captures-all-starred-900x510", size: compact)
    }

    @Test func offlineEmptyStateAndConfiguredAgentStatusLine() {
        let activity = InboxActivity()
        activity.destination = BridgeSettings.defaultURL
        activity.online = true
        activity.clients = []
        activity.configuredAgents = ["Claude Code", "VS Code"]
        #expect(activity.ready)
        #expect(activity.title == "Hub active · Claude Code, VS Code")
        let configuredStatus = StudioInbox.statusLine(for: activity)
        #expect(configuredStatus.ready)
        #expect(configuredStatus.text == "Hub active · Claude Code, VS Code")

        activity.online = false
        activity.configuredAgents = []
        activity.receiptsUnavailable = true
        activity.recent = []
        #expect(!activity.ready)
        let offlineStatus = StudioInbox.statusLine(for: activity)
        #expect(!offlineStatus.ready)
        #expect(offlineStatus.text == "Connect an agent")
    }

    @Test func renderOnboardingAuditVisualProofs() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["FOVEO_AUDIT_PROOFS"], !outputDir.isEmpty else { return }
        Outside.makeInert()

        func render<V: View>(_ view: V, name: String, size: CGSize) async throws {
            for dark in [false, true] {
                let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let content = view
                    .frame(width: size.width, height: size.height)
                    .environment(\.colorScheme, dark ? .dark : .light)
                let host = NSHostingView(rootView: content)
                host.appearance = appearance
                host.frame = CGRect(origin: .zero, size: size)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
                host.layoutSubtreeIfNeeded()
                let rep = try #require(NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: Int(size.width * 2),
                    pixelsHigh: Int(size.height * 2),
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                ))
                rep.size = size
                host.cacheDisplay(in: host.bounds, to: rep)
                let png = try #require(rep.representation(using: .png, properties: [:]))
                let dir = URL(fileURLWithPath: outputDir).appendingPathComponent(dark ? "dark" : "light")
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try png.write(to: dir.appendingPathComponent(name + ".png"))
            }
        }

        // 1. Welcome Step 2 (showing ⌃⇧A)
        try await render(
            WelcomeView(permitted: true, login: false, finish: {}),
            name: "welcome",
            size: CGSize(width: 560, height: 436)
        )

        // 2. Settings -> Connections (with VS Code + Copy link + Get extension)
        let setup = BridgeSetup(saved: BridgeSettings.defaultURL)
        setup.connected = true
        setup.agents = ["Claude Code", "Codex", "Cursor", "VS Code"]
        setup.enabled = ["Claude Code", "VS Code"]
        setup.activeAgents = ["Claude Code"]
        try await render(
            SettingsContent(model: SettingsModel(), section: .connections, setup: setup),
            name: "settings-connections",
            size: CGSize(width: 780, height: 580)
        )

        // 3. StudioInbox offline empty state
        let offlineActivity = InboxActivity()
        offlineActivity.destination = BridgeSettings.defaultURL
        offlineActivity.online = false
        offlineActivity.receiptsUnavailable = true
        offlineActivity.recent = []
        let state = StudioState()
        state.navigate(.inbox)
        try await render(
            StudioInbox(activity: offlineActivity, items: [], state: state),
            name: "inbox-offline",
            size: CGSize(width: 920, height: 540)
        )

        // 4. Settings -> Preferences (shortcuts with toggles + ⌃⇧A)
        try await render(
            SettingsContent(model: SettingsModel(), section: .general, setup: setup),
            name: "settings-general",
            size: CGSize(width: 780, height: 640)
        )
    }

    @Test func browserBatchSendsAgainFromTheHubsStoredImage() async throws {
        Outside.makeInert()
        let harness = try await EnrichedHubHarness()
        defer { harness.hub.stop() }
        let (browserPNG, _) = try renderSyntheticBrowserPNG(headline: "Pricing that reads", accent: .orange)
        let payload: JSONObject = [
            "source": "browser",
            "url": "https://foveo-ten.vercel.app/pricing",
            "title": "Foveo Pricing",
            "viewport": ["width": 1440, "height": 900, "dpr": 2],
            "screenshotDataUrl": "data:image/png;base64," + browserPNG.base64EncodedString(),
            "pins": [
                ["number": 1, "note": "Make the primary button full contrast", "element": ["selector": "button.cta"]],
                ["number": 2, "note": "Tighten the badge padding", "element": ["selector": "span.badge"]],
            ] as [JSONObject],
        ]
        _ = try await harness.rawPost("pins", payload, origin: "chrome-extension://foveotest", status: 201)
        let original = try #require(try await harness.client.batches().first)
        #expect(original.source == "browser" && original.hasThumbnail == true)
        // No local captures, but the Hub still has the image: Send Again stays available.
        #expect(StudioInbox.actions(for: original, captures: []).hasSendAgain)
        #expect(StudioInbox.inspectorActions(for: original, captures: []).hasSendAgain)

        let activity = InboxActivity()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let target = BridgeTarget(id: "web-thread", name: "Web Polish")
        let outcome = await StudioInbox.resendStored(original, note: "Check again after the fix", target: target,
                                                     activity: activity, connect: { harness.client }, board: board)
        guard case .sent(let receipt) = outcome else {
            Issue.record("Expected the browser batch to send again, got \(outcome)")
            return
        }
        #expect(receipt.batchId == "#2")
        #expect(board.string(forType: .string) == receipt.prompt)
        let resent = try #require(try await harness.client.batches().first { $0.batchId == "#2" })
        #expect(resent.status == .queued)
        #expect(resent.pins?.map(\.number) == [1, 2])
        #expect(resent.pins?.map(\.note) == ["Make the primary button full contrast", "Tighten the badge padding"])
        #expect(resent.targetName == "Web Polish")
        #expect(resent.note == "Check again after the fix")
        #expect(resent.hasThumbnail == true)
        #expect(try await harness.client.thumbnailData(for: "#2") == browserPNG)
        #expect(activity.recent.contains { $0.batchId == "#2" })

        var imageless = original
        imageless.hasThumbnail = false
        #expect(!StudioInbox.canSendAgain(imageless, captures: []))
        let refused = await StudioInbox.resendStored(imageless, activity: activity, connect: { harness.client })
        #expect(refused == .failed("This batch has no saved screenshot to send"))
        #expect(try await harness.client.batches().count == 2)
    }
}
