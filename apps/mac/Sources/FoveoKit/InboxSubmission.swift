import Foundation

/// Translate the two wire shapes into the records shared with the CLI.
struct InboxSubmission {
    var batch: JSONObject
    var images = [(JSONObject, Data)]()
    var pins = [JSONObject]()

    init(local batch: DesktopBatch) throws {
        let pins = try JSONSerialization.jsonObject(with: JSONEncoder().encode(batch.pins))
        let frames = batch.captures.map { _ in JSONObject() }
        var raw: JSONObject = ["source": batch.source, "appName": batch.appName, "windowTitle": batch.windowTitle,
                               "batchNote": batch.batchNote, "pins": pins, "captures": frames]
        if let url = batch.url { raw["url"] = url }
        if let id = batch.targetId { raw["targetId"] = id }
        if let name = batch.targetName { raw["targetName"] = name }
        try self.init(raw, localImages: batch.captures)
    }

    init(_ raw: JSONObject) throws { try self.init(raw, localImages: nil) }

    private init(_ raw: JSONObject, localImages: [DesktopBatch.Capture]?) throws {
        let desktop = raw.string("source") == "desktop"
        guard desktop || raw["source"] == nil || raw.string("source") == "browser",
              raw["captures"] == nil || raw["captures"] is [JSONObject],
              raw["pins"] == nil || raw["pins"] is [JSONObject] else { throw InboxError.invalid }
        let items = raw["pins"] as? [JSONObject] ?? []
        var frames = raw["captures"] as? [JSONObject] ?? []
        let app = raw.trimmed("appName")
        let now = Date().ISO8601Format()
        var url = raw.trimmed("url")
        var title = raw.string("title")
        var numbers = [Int]()
        var mapping = Array(repeating: [Int](), count: frames.count)
        if desktop {
            guard !frames.isEmpty else { throw InboxError.invalid }
            for key in ["appName", "windowTitle", "batchNote", "url", "targetId", "targetName"]
                where raw[key] != nil && !(raw[key] is String) { throw InboxError.invalid }
            if url.isEmpty {
                let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.!~*'()"))
                url = "desktop://" + ((app.isEmpty ? "mac" : app).addingPercentEncoding(withAllowedCharacters: allowed) ?? "mac")
            }
            title = raw.string("windowTitle")
            if title.isEmpty { title = app.isEmpty ? "Mac" : app }
            var seen = Set<Int>()
            for item in items {
                let index = item["captureIndex"] as? Int ?? 0
                guard let n = item["number"] as? Int, n > 0, seen.insert(n).inserted,
                      item["note"] is String, item["captureIndex"] == nil || item["captureIndex"] is Int,
                      frames.indices.contains(index) else { throw InboxError.invalid }
                for key in ["x", "y"] where item[key] != nil && !(item[key] is Double) { throw InboxError.invalid }
                if let bounds = item["bounds"] {
                    guard let box = bounds as? [String: Double], box["x"] != nil, box["y"] != nil,
                          (box["width"] ?? -1) >= 0, (box["height"] ?? -1) >= 0 else { throw InboxError.invalid }
                }
                numbers.append(n)
                mapping[index].append(n)
            }
        } else {
            guard !url.isEmpty, let first = items.first, items.allSatisfy({ $0["element"] is JSONObject }),
                  frames.count <= 4 else { throw InboxError.invalid }
            numbers = items.enumerated().map { $0.element["number"] as? Int ?? $0.offset + 1 }
            if frames.isEmpty, let png = raw["screenshotDataUrl"] as? String {
                var frame = first.fields("scrollX", "scrollY")
                frame["viewport"] = raw["viewport"]
                frame["screenshotDataUrl"] = png
                frame["pinNumbers"] = numbers
                frames = [frame]
            }
            mapping = try frames.map { frame in
                guard let group = frame["pinNumbers"] as? [Int], !group.isEmpty,
                      group.allSatisfy(numbers.contains) else { throw InboxError.invalid }
                return group
            }
        }

        let common: JSONObject = ["url": url, "title": title, "createdAt": now]
        let source = desktop ? "desktop" : "browser"
        batch = common
        batch["source"] = source
        batch["origin"] = LocalInboxStore.origin(url)
        for field in ["targetId", "targetName"] where !raw.trimmed(field).isEmpty { batch[field] = raw.trimmed(field) }
        for (index, frame) in frames.enumerated() {
            let png: Data
            if let localImages {
                png = localImages[index].png
            } else {
                var encoded = frame.trimmed("screenshotDataUrl")
                let prefix = "data:image/png;base64,"
                if encoded.hasPrefix(prefix) { encoded.removeFirst(prefix.count) }
                guard let decoded = Data(base64Encoded: encoded), decoded.count <= DesktopBatch.pngLimit else {
                    throw InboxError.invalid
                }
                png = decoded
            }
            guard png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { throw InboxError.invalid }
            let id = try Self.id("cap")
            var record = common
            record["id"] = id
            record["fileName"] = id + ".png"
            record["mimeType"] = "image/png"
            record["pinNumbers"] = mapping[index]
            if !desktop { record.merge(frame.fields("viewport", "scrollX", "scrollY")) { _, value in value } }
            images.append((record, png))
        }
        let ids = images.map { $0.0.string("id") }
        batch["captureId"] = ids.first
        if desktop {
            batch["captureIds"] = ids
            if items.isEmpty { batch["shotStatus"] = "open" }
            if raw["appName"] != nil { batch["appName"] = app }
            batch["windowTitle"] = raw["windowTitle"]
            batch["batchNote"] = raw["batchNote"]
        }
        let errors = ((desktop ? nil : raw["consoleErrors"] as? [JSONObject]) ?? []).suffix(20).map { error in
            ["type": error.string("type") == "unhandledrejection" ? "unhandledrejection" : "error",
             "message": String(error.string("message").prefix(500)), "timestamp": error["timestamp"] as? String ?? now]
        }
        let failures = Self.networkErrors(desktop ? nil : raw["networkErrors"])
        for (index, item) in items.enumerated() {
            var pin = common
            let requested = desktop ? "" : item.trimmed("id")
            pin["id"] = requested.isEmpty ? try Self.id("pin") : requested
            pin["number"] = numbers[index]
            pin["source"] = source
            pin["note"] = item.trimmed("note")
            pin["status"] = "open"
            pin["consoleErrors"] = errors
            if !failures.isEmpty { pin["networkErrors"] = failures }
            let viewport = desktop ? nil : (item["viewport"] ?? raw["viewport"]) as? JSONObject
            pin["viewport"] = ["width": viewport?["width"] as? Double ?? 0, "height": viewport?["height"] as? Double ?? 0,
                               "dpr": viewport?["dpr"] as? Double ?? 1]
            for key in ["scrollX", "scrollY"] { pin[key] = desktop ? 0 : item[key] as? Double ?? 0 }
            if desktop {
                pin.merge(item.fields("x", "y", "bounds")) { _, value in value }
                pin["captureIndex"] = item["captureIndex"] as? Int ?? 0
            } else {
                pin["kind"] = item["kind"] as? String ?? "element"
                pin["element"] = item["element"]
            }
            let linked = ids.indices.filter { mapping[$0].contains(numbers[index]) }.map { ids[$0] }
            if let first = linked.first { pin["captureId"] = first; pin["captureIds"] = linked }
            pins.append(pin)
        }
    }

    private static func id(_ prefix: String) throws -> String {
        try "\(prefix)_\(Int(Date().timeIntervalSince1970 * 1000))_\(randomHex(4))"
    }

    private static func networkErrors(_ raw: Any?) -> [JSONObject] {
        ((raw as? [JSONObject]) ?? []).suffix(5).compactMap { item in
            guard var parts = URLComponents(string: item.string("urlPath")), parts.host != nil,
                  ["https", "http"].contains(parts.scheme), let status = item["status"] as? Int,
                  status == 0 || (400...599).contains(status),
                  item.string("method").range(of: "^[a-zA-Z]{1,24}$", options: .regularExpression) != nil,
                  let date = (try? Date(item.string("timestamp"), strategy: .iso8601)) ??
                    (try? Date(item.string("timestamp"), strategy: .iso8601.time(includingFractionalSeconds: true)))
            else { return nil }
            parts.query = nil
            parts.fragment = nil
            parts.user = nil
            parts.password = nil
            guard let path = parts.string else { return nil }
            return ["method": item.string("method").uppercased(), "urlPath": path, "status": status,
                    "timestamp": date.ISO8601Format(.iso8601.time(includingFractionalSeconds: true))]
        }
    }
}
