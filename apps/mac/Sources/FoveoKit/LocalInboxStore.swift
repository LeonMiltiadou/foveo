import Foundation
import Security

typealias JSONObject = [String: Any]

extension Dictionary where Key == String, Value == Any {
    func string(_ key: String) -> String { self[key] as? String ?? "" }
    func trimmed(_ key: String) -> String { string(key).trimmingCharacters(in: .whitespacesAndNewlines) }
    func fields(_ keys: String...) -> JSONObject { filter { keys.contains($0.key) } }
}

enum InboxError: Error { case invalid, busy, storage }

func randomHex(_ count: Int) throws -> String {
    var bytes = [UInt8](repeating: 0, count: count)
    guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw InboxError.storage }
    return bytes.map { String(format: "%02x", $0) }.joined()
}

/// Stage in the destination directory with owner-only permissions from the first byte.
enum PrivateFile {
    static func write(_ data: Data, to url: URL, replace: Bool = true) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let temp = folder.appendingPathComponent(UUID().uuidString)
        let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { throw InboxError.storage }
        defer { unlink(temp.path) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: data)
        try file.close()
        let result = replace ? rename(temp.path, url.path) : link(temp.path, url.path)
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }
}

struct LocalInboxStore {
    static var directory: URL { BridgeClient.directory }

    let directory: URL
    var config: URL { directory.appendingPathComponent("config.json") }
    private var file: URL { directory.appendingPathComponent("store.json") }
    private var images: URL { directory.appendingPathComponent("captures") }

    func prepare() throws -> String {
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: config.path)) == nil else {
            throw InboxError.storage
        }
        return try locked {
            let data = try PrivateFile.read(config)
            var values = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? JSONObject } ?? [:]
            let existing = values.trimmed("token")
            if existing.count >= 16, existing.rangeOfCharacter(from: .controlCharacters) == nil {
                guard chmod(config.path, 0o600) == 0 else { throw InboxError.storage }
                if values["createdAt"] is String { return existing }
            } else {
                values["token"] = try randomHex(32)
            }
            values["createdAt"] = Date().ISO8601Format()
            do {
                try PrivateFile.write(JSONSerialization.data(withJSONObject: values), to: config, replace: data != nil)
                return values.trimmed("token")
            } catch POSIXError.EEXIST {
                // A CLI process won the exclusive create.
                let winner = try JSONSerialization.jsonObject(with: Data(contentsOf: config)) as? JSONObject
                guard let token = winner?.trimmed("token"), token.count >= 16 else { throw InboxError.busy }
                return token
            }
        }
    }

    // Share the CLI's exclusive-create lock and stale lock recovery. Never run on the UI thread.
    private func locked<T>(_ operation: () throws -> T) throws -> T {
        let lock = directory.appendingPathComponent(".store.lock")
        let deadline = Date().addingTimeInterval(4)
        while true {
            let fd = open(lock.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            if fd >= 0 {
                defer { close(fd); unlink(lock.path) }
                return try operation()
            }
            guard errno == EEXIST, Date() < deadline else { throw InboxError.busy }
            if let modified = lock.modificationDate, modified.timeIntervalSinceNow < -15 { unlink(lock.path) }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    struct Snapshot {
        var next = 1
        var batches = [String: JSONObject]()
        var pins = [JSONObject]()
        var captures = [String: JSONObject]()

        var json: JSONObject {
            ["version": 1, "nextBatchNumber": next, "batches": batches, "pins": pins, "captures": captures]
        }

        var summaries: [JSONObject] {
            let groups = Dictionary(grouping: pins, by: Self.key)
            return batches.sorted { ($0.value["number"] as? Int ?? 0) > ($1.value["number"] as? Int ?? 0) }
                .prefix(20).map { id, batch in
                    let items = groups[id] ?? []
                    let open = batch.string("shotStatus") == "open" || items.contains { $0.string("status") == "open" }
                    let status = open ? (batch["readAt"] == nil ? "queued" : "read") : "resolved"
                    return ["batchId": id, "status": status, "pinCount": items.count,
                            "readBy": batch["readBy"] ?? NSNull(), "readAt": batch["readAt"] ?? NSNull(),
                            "createdAt": batch.string("createdAt"), "prompt": LocalInboxStore.prompt(id)]
                }
        }

        static func batch(_ value: String) -> String {
            let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let digits = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
            if let n = Int(digits), n >= 0 { return "#\(n)" }
            return raw
        }

        static func key(_ pin: JSONObject) -> String {
            let id = batch(pin.string("batchId"))
            return id.isEmpty ? "legacy:" + LocalInboxStore.origin(pin.string("url")) : id
        }

        static func ids(_ item: JSONObject) -> [String] {
            item["captureIds"] as? [String] ?? [item["captureId"] as? String].compactMap { $0 }
        }
    }

    func read() throws -> Snapshot {
        guard let data = try PrivateFile.read(file) else { return Snapshot() }
        guard let json = try JSONSerialization.jsonObject(with: data) as? JSONObject,
              json["version"] == nil || json["version"] as? Int == 1,
              json["batches"] == nil || json["batches"] is [String: JSONObject],
              let pins = json["pins"] as? [JSONObject], let captures = json["captures"] as? [String: JSONObject]
        else { throw InboxError.storage }
        let batches = json["batches"] as? [String: JSONObject] ?? [:]
        let highest = max(batches.values.compactMap { $0["number"] as? Int }.max() ?? 0,
                          pins.compactMap { Int(Snapshot.key($0).dropFirst()) }.max() ?? 0)
        guard highest < Int.max else { throw InboxError.storage }
        return Snapshot(next: max(1, highest + 1, json["nextBatchNumber"] as? Int ?? 1),
                        batches: batches, pins: pins, captures: captures)
    }

    private func update(_ change: (inout Snapshot) throws -> JSONObject) throws -> JSONObject {
        try locked {
            var store = try read()
            let result = try change(&store)
            try PrivateFile.write(JSONSerialization.data(withJSONObject: store.json), to: file)
            return result
        }
    }

    static func origin(_ url: String) -> String {
        guard let parts = URLComponents(string: url), let scheme = parts.scheme, let host = parts.percentEncodedHost
        else { return url }
        return scheme + "://" + host + (parts.port.map { ":\($0)" } ?? "")
    }

    func image(_ record: JSONObject) -> URL? {
        let name = record.string("fileName")
        guard name.hasSuffix(".png"), !name.contains("/"), !name.contains("\0") else { return nil }
        return images.appendingPathComponent(name)
    }

    func submit(_ raw: JSONObject) throws -> JSONObject {
        try submit(InboxSubmission(raw))
    }

    func submit(_ input: InboxSubmission) throws -> JSONObject {
        var written = [URL]()
        do {
            return try update { store in
                let number = store.next
                guard number < Int.max else { throw InboxError.storage }
                let id = "#\(number)"
                store.next += 1
                var batch = input.batch
                batch["id"] = id
                batch["number"] = number
                var records = [JSONObject]()
                for (var record, png) in input.images {
                    guard let url = image(record) else { throw InboxError.invalid }
                    try PrivateFile.write(png, to: url, replace: false)
                    written.append(url)
                    record["batchId"] = id
                    store.captures[record.string("id")] = record
                    records.append(record.fields("id", "pinNumbers"))
                }
                var used = Set(store.pins.map { $0.string("id") })
                var pins = input.pins
                for index in pins.indices {
                    var pinID = pins[index].string("id")
                    if used.contains(pinID) { pinID += "_b\(number)" }
                    while used.contains(pinID) { pinID += "_" + (try randomHex(2)) }
                    used.insert(pinID)
                    pins[index]["id"] = pinID
                    pins[index]["batchId"] = id
                }
                store.pins += pins
                store.batches[id] = batch
                var reply = batch.fields("origin", "source", "captureId")
                reply["ok"] = true
                reply["batchId"] = id
                reply["prompt"] = Self.prompt(id)
                reply["captures"] = records
                reply["count"] = pins.count
                reply["pins"] = pins
                return reply
            }
        } catch {
            for url in written { try? FileManager.default.removeItem(at: url) }
            throw error
        }
    }

    static func prompt(_ id: String) -> String {
        "Check Foveo batch \(id) (get_pins) and fix the items."
    }

    func markRead(batchIDs: [String], by reader: String) throws {
        guard !batchIDs.isEmpty else { return }
        _ = try update { store in
            for id in batchIDs where store.batches[id] != nil && store.batches[id]?["readAt"] == nil {
                store.batches[id]?["readBy"] = reader
                store.batches[id]?["readAt"] = Date().ISO8601Format()
            }
            return [:]
        }
    }

    func resolve(_ args: JSONObject) throws -> JSONObject {
        guard args["batchId"] == nil || args["batchId"] is String,
              args["pinIds"] == nil || args["pinIds"] is [String] else { throw InboxError.invalid }
        let batch = Snapshot.batch(args.string("batchId"))
        let ids = Set(args["pinIds"] as? [String] ?? [])
        let all = args["all"] as? Bool ?? false
        guard all == (batch.isEmpty && ids.isEmpty) else { throw InboxError.invalid }
        return try update { store in
            var resolved = [String]()
            var shots = 0
            let now = Date().ISO8601Format()
            func mark(_ item: inout JSONObject, _ field: String) {
                item[field] = "resolved"
                item["resolvedAt"] = now
                if !args.trimmed("resolution").isEmpty { item["resolution"] = args.trimmed("resolution") }
            }
            for (key, value) in store.batches where value.string("shotStatus") == "open" && ids.isEmpty && (all || key == batch) {
                var shot = value
                mark(&shot, "shotStatus")
                store.batches[key] = shot
                shots += 1
            }
            for index in store.pins.indices {
                let pin = store.pins[index]
                guard pin.string("status") == "open", batch.isEmpty || Snapshot.key(pin) == batch,
                      ids.isEmpty || ids.contains(pin.string("id")) else { continue }
                mark(&store.pins[index], "status")
                resolved.append(pin.string("id"))
            }
            var reply: JSONObject = ["resolvedIds": resolved, "resolvedShots": shots,
                                     "remainingOpen": store.pins.filter { $0.string("status") == "open" }.count]
            if !batch.isEmpty { reply["batchId"] = batch }
            return reply
        }
    }

    func clear(_ args: JSONObject) throws -> JSONObject {
        let batch = Snapshot.batch(args.string("batchId"))
        guard args["batchId"] == nil || !batch.isEmpty else { throw InboxError.invalid }
        var files = [URL]()
        let result = try update { store in
            let before = store.pins.count
            store.pins.removeAll { batch.isEmpty || Snapshot.key($0) == batch }
            if batch.isEmpty { store.batches.removeAll() } else { store.batches.removeValue(forKey: batch) }
            let kept = Set(store.pins.flatMap(Snapshot.ids) + store.batches.values.flatMap { $0["captureIds"] as? [String] ?? [] })
            for (id, record) in store.captures where !kept.contains(id) {
                store.captures.removeValue(forKey: id)
                if let url = image(record) { files.append(url) }
            }
            var reply: JSONObject = ["clearedPins": before - store.pins.count, "clearedCaptures": files.count]
            if !batch.isEmpty { reply["batchId"] = batch }
            return reply
        }
        for url in files { try? FileManager.default.removeItem(at: url) }
        return result
    }
}
