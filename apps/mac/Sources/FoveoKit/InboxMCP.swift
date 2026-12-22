import Foundation

extension LocalInboxStore.Snapshot {
    var openBatches: [JSONObject] {
        let groups = Dictionary(grouping: pins, by: Self.key)
        let keys = Set(groups.keys).union(batches.keys)
        return keys.compactMap { key -> JSONObject? in
            let group = groups[key] ?? []
            let active = group.filter { $0.string("status") == "open" }
            var batch = batches[key] ?? [:]
            guard !active.isEmpty || batch.string("shotStatus") == "open" else { return nil }
            if let first = active.first, batch.isEmpty {
                batch = first.fields("title", "url", "createdAt", "source")
                batch["id"] = key
                batch["origin"] = LocalInboxStore.origin(first.string("url"))
                batch["number"] = Int(key.dropFirst()) ?? 0
            }
            batch["openCount"] = active.count
            batch["resolvedCount"] = group.count - active.count
            batch["totalCount"] = group.count
            let preview = [batch.trimmed("batchNote"), active.first?.trimmed("note") ?? ""].first { !$0.isEmpty }
            batch["previewNote"] = String((preview ?? (active.isEmpty ? "(screenshot)" : "(no note)")).prefix(120))
            return batch
        }.sorted { ($0["number"] as? Int ?? 0) > ($1["number"] as? Int ?? 0) }
    }

    func matching(_ args: JSONObject) -> Self {
        let batch = Self.batch(args.string("batchId"))
        let status = args["status"] as? String ?? "open"
        let url = args.trimmed("url").lowercased()
        func matches(_ key: String, _ item: JSONObject, _ field: String) -> Bool {
            (batch.isEmpty || key == batch) && (status == "all" || item.string(field) == status) &&
                (url.isEmpty || item.string("url").lowercased().contains(url))
        }
        var result = Self()
        result.pins = pins.filter { matches(Self.key($0), $0, "status") }
        let keys = Set(result.pins.map(Self.key))
        result.batches = batches.filter { key, item in
            keys.contains(key) || (item["shotStatus"] != nil && matches(key, item, "shotStatus"))
        }
        let ids = Set(result.pins.flatMap(Self.ids) + result.batches.values.flatMap { $0["captureIds"] as? [String] ?? [] })
        result.captures = captures.filter { ids.contains($0.key) }
        return result
    }
}

struct InboxMCP {
    let store: LocalInboxStore
    var reader = "AI"
    var createPairURL: (() throws -> (url: String, expiresInMs: Int))? = nil
    /// Tools another part of the hub serves (Hands), listed after the Eyes tools.
    var extraTools: [JSONObject] = []
    private static let resolutionGuidance = "Use batchId only after addressing every request and question in the batch, including the batch note. For partial progress, pass only the completed pinIds."
    static let tools: [JSONObject] = {
        let string = ["type": "string"], boolean = ["type": "boolean"]
        func tool(_ name: String, _ description: String, _ properties: JSONObject) -> JSONObject {
            ["name": name, "description": description,
             "inputSchema": ["type": "object", "properties": properties, "additionalProperties": false] as JSONObject]
        }
        return [
            tool("get_pins", "Read desktop or Chrome screenshots and notes for questions, design reviews, feature requests or bug fixes. Choose a batchId like #4 to isolate a project.",
                 ["batchId": string, "url": string, "includeScreenshot": boolean,
                  "status": ["type": "string", "enum": ["open", "resolved", "all"]] as JSONObject]),
            tool("resolve_pins", "Mark completed requests resolved. " + resolutionGuidance,
                 ["batchId": string, "resolution": string, "all": boolean,
                  "pinIds": ["type": "array", "items": string] as JSONObject]),
            tool("clear_pins", "Delete a batch and its captures. Omitting batchId deletes the entire inbox.", ["batchId": string]),
            tool("pair_device", "Generate a short-lived local pairing link to connect the Foveo browser extension on this Mac.", [:])
        ]
    }()

    func handle(_ request: JSONObject) -> JSONObject? {
        let id = request["id"] ?? NSNull()
        func failure(_ code: Int, _ message: String) -> JSONObject {
            ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message] as JSONObject]
        }
        guard request.string("jsonrpc") == "2.0", let method = request["method"] as? String else {
            return failure(-32600, "Invalid request")
        }
        guard request["id"] != nil else { return nil }
        let params = request["params"] as? JSONObject ?? [:]
        let result: JSONObject
        switch method {
        case "initialize":
            let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
            let version = params.string("protocolVersion")
            result = ["protocolVersion": versions.contains(version) ? version : versions[0],
                      "capabilities": ["tools": ["listChanged": true] as JSONObject], "serverInfo": ["name": "foveo", "version": AppVersion.current() ?? "0.2.0"]]
        case "ping": result = [:]
        case "tools/list": result = ["tools": Self.tools + extraTools]
        case "tools/call":
            let name = params.string("name")
            guard let spec = Self.tools.first(where: { $0.string("name") == name }),
                  let schema = spec["inputSchema"] as? JSONObject, let fields = schema["properties"] as? JSONObject,
                  params["arguments"] == nil || params["arguments"] is JSONObject else { return failure(-32602, "Invalid tool call") }
            let args = params["arguments"] as? JSONObject ?? [:]
            guard args.allSatisfy({ key, value in
                guard fields[key] != nil else { return false }
                switch key {
                case "includeScreenshot", "all": return CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID()
                case "status": return ["all", "open", "resolved"].contains(value as? String)
                case "pinIds": return value is [String]
                default: return value is String
                }
            }) else { return failure(-32602, "Invalid arguments") }
            do {
                switch name {
                case "get_pins": result = try get(args)
                case "resolve_pins":
                    let info = try store.resolve(args)
                    let count = (info["resolvedIds"] as? [String] ?? []).count
                    result = report("Resolved \(count) pins and \(info["resolvedShots"] as? Int ?? 0) desktop submissions. Remaining open pins: \(info["remainingOpen"] as? Int ?? 0).", info)
                case "pair_device":
                    guard let createPairURL else {
                        result = ["isError": true, "content": [["type": "text", "text": "Pairing is only available while Foveo's local inbox is running."]]]
                        break
                    }
                    let pair = try createPairURL()
                    let minutes = max(1, pair.expiresInMs / 60_000)
                    let unit = minutes == 1 ? "minute" : "minutes"
                    result = report(
                        "Open this link in your browser to pair the Foveo extension (expires in \(minutes) \(unit)):\n\(pair.url)",
                        ["ok": true, "pairUrl": pair.url, "expiresInMs": pair.expiresInMs]
                    )
                default:
                    let info = try store.clear(args)
                    result = report("Cleared \(info["clearedPins"] as? Int ?? 0) pins and \(info["clearedCaptures"] as? Int ?? 0) captures.", info)
                }
            } catch {
                result = ["isError": true, "content": [["type": "text", "text": "Check the batch or pin selection and try again."]]]
            }
        default: return failure(-32601, "Method not found")
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func report(_ message: String, _ info: JSONObject) -> JSONObject {
        ["content": [["type": "text", "text": message]], "structuredContent": info]
    }

    private func get(_ args: JSONObject) throws -> JSONObject {
        let inbox = try store.read()
        if args.trimmed("batchId").isEmpty, args.trimmed("url").isEmpty,
           (args["status"] as? String ?? "open") == "open" {
            let open = inbox.openBatches
            if open.count > 1 {
                let lines = open.map { "\($0.string("id")) · \($0.string("title")) (\($0.string("url"))) · \($0.string("previewNote"))" }
                let text = "Found \(open.count) open pin batches. Call get_pins with the matching batchId.\n" + lines.joined(separator: "\n")
                return ["content": [["type": "text", "text": text]]]
            }
        }
        let view = inbox.matching(args)
        let batches = view.batches.values.sorted { $0.string("createdAt") > $1.string("createdAt") }
        var lines = [String]()
        for batch in batches {
            lines.append("Batch \(batch.string("id")) · \(batch.string("title")) (\(batch.string("url")))")
            for key in ["appName", "windowTitle", "batchNote", "targetName", "shotStatus", "resolution"] where batch[key] != nil {
                lines.append("\(key): \(batch.string(key))")
            }
        }
        for pin in view.pins {
            let frame = pin["captureIndex"] as? Int
            let label = frame.map { " · Frame \($0 + 1)" } ?? ""
            lines.append("Batch \(pin.string("batchId")) · Pin #\(pin["number"] as? Int ?? 0) (\(pin.string("id")))\(label) · \(pin.string("status")): \(pin.string("note"))")
            let details = pin.fields("x", "y", "bounds", "resolution", "element", "viewport", "consoleErrors", "networkErrors")
            lines.append(String(decoding: try JSONSerialization.data(withJSONObject: details, options: .withoutEscapingSlashes), as: UTF8.self))
        }
        if lines.isEmpty { lines.append("No matching pins found.") }
        else { lines.append("Call resolve_pins with a short resolution. " + Self.resolutionGuidance) }
        var captures = [JSONObject]()
        var images = [JSONObject]()
        let ordered = batches.flatMap { $0["captureIds"] as? [String] ?? [] } + view.pins.flatMap(LocalInboxStore.Snapshot.ids)
        var seen = Set<String>()
        for id in ordered where seen.insert(id).inserted {
            guard let record = view.captures[id] else { continue }
            captures.append(record.fields("id", "batchId", "pinNumbers"))
            guard args["includeScreenshot"] as? Bool != false, let url = store.image(record),
                  let png = try? Data(contentsOf: url) else { continue }
            let labels = (record["pinNumbers"] as? [Int] ?? []).map { "Pin #\($0)" }.joined(separator: ", ")
            lines.append("Screenshot \(images.count + 1) (Batch \(record.string("batchId"))) \(labels)")
            images.append(["type": "image", "mimeType": "image/png", "data": png.base64EncodedString()])
        }
        let unread = view.batches.compactMap { id, batch in batch["readAt"] == nil ? id : nil }
        try store.markRead(batchIDs: unread, by: reader)
        let info: JSONObject = ["pins": view.pins, "batches": batches, "captures": captures]
        return ["content": [["type": "text", "text": lines.joined(separator: "\n")]] + images, "structuredContent": info]
    }
}
