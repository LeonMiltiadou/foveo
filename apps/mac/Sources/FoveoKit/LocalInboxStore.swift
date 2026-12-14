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
    static let retentionInterval: TimeInterval = 7 * 86_400
    private static let pngHeader: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]

    let directory: URL
    var config: URL { directory.appendingPathComponent("config.json") }
    private var file: URL { directory.appendingPathComponent("store.json") }
    private var images: URL { directory.appendingPathComponent("captures") }

    private static let fractionalISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let standardISO8601 = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    static func parseDate(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (try? fractionalISO8601.parse(trimmed))
            ?? (try? standardISO8601.parse(trimmed))
    }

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
        var imagesDirectory: URL? = nil

        var json: JSONObject {
            ["version": 1, "nextBatchNumber": next, "batches": batches, "pins": pins, "captures": captures]
        }

        var summaries: [JSONObject] {
            summaries(limit: 50)
        }

        func summaries(limit: Int) -> [JSONObject] {
            let groups = Dictionary(grouping: pins, by: Self.key)
            let allKeys = Set(groups.keys).union(batches.keys).filter { key in
                if let items = groups[key], !items.isEmpty { return true }
                return batches[key]?["shotStatus"] != nil
            }
            let sortedKeys = allKeys.sorted { lhs, rhs in
                let leftBatch = batches[lhs] ?? [:]
                let rightBatch = batches[rhs] ?? [:]
                let leftNum = (leftBatch["number"] as? Int) ?? Self.batchNumber(lhs)
                let rightNum = (rightBatch["number"] as? Int) ?? Self.batchNumber(rhs)
                if leftNum != rightNum { return leftNum > rightNum }
                let leftCreated = !leftBatch.string("createdAt").isEmpty
                    ? leftBatch.string("createdAt")
                    : (groups[lhs]?.first?.string("createdAt") ?? "")
                let rightCreated = !rightBatch.string("createdAt").isEmpty
                    ? rightBatch.string("createdAt")
                    : (groups[rhs]?.first?.string("createdAt") ?? "")
                return leftCreated > rightCreated
            }
            let capped = max(1, min(limit, 100))
            return sortedKeys.prefix(capped).map { id in
                let items = (groups[id] ?? []).sorted {
                    let left = $0["number"] as? Int ?? 0
                    let right = $1["number"] as? Int ?? 0
                    if left != right { return left < right }
                    return $0.string("createdAt") < $1.string("createdAt")
                }
                let batch = batches[id] ?? [:]
                let open = batch.string("shotStatus") == "open" || items.contains { $0.string("status") == "open" }
                let readAt = batch.trimmed("readAt")
                let readBy = batch.trimmed("readBy")
                let status = open ? (readAt.isEmpty ? "queued" : "read") : "resolved"
                let createdAt = !batch.trimmed("createdAt").isEmpty
                    ? batch.trimmed("createdAt")
                    : (items.first?.trimmed("createdAt") ?? "")
                let rawURL = !batch.trimmed("url").isEmpty
                    ? batch.trimmed("url")
                    : (items.first?.trimmed("url") ?? "")
                let rawTitle = !batch.trimmed("title").isEmpty
                    ? batch.trimmed("title")
                    : (items.first?.trimmed("title") ?? "")
                let rawSource = !batch.trimmed("source").isEmpty
                    ? batch.trimmed("source")
                    : (items.first?.trimmed("source") ?? "")
                let source = (rawSource == "desktop" || rawURL.hasPrefix("desktop://")) ? "desktop" : "browser"
                let sourceLabel = source == "desktop"
                    ? Self.desktopSourceLabel(batch: batch, url: rawURL, title: rawTitle)
                    : Self.browserSourceLabel(url: rawURL, title: rawTitle)
                let pageUrl = Self.httpPageURL(rawURL)
                let note = batch.trimmed("batchNote")
                let targetName = batch.trimmed("targetName")
                let resolvedAt: String? = if !open {
                    if !batch.trimmed("resolvedAt").isEmpty {
                        batch.trimmed("resolvedAt")
                    } else {
                        items.map { $0.trimmed("resolvedAt") }.filter { !$0.isEmpty }.max()
                    }
                } else {
                    nil
                }
                let pinSummaries: [JSONObject] = items.enumerated().map { index, pin in
                    let pinStatus = pin.trimmed("status")
                    return [
                        "id": pin.string("id"),
                        "number": pin["number"] as? Int ?? (index + 1),
                        "note": pin.string("note"),
                        "status": pinStatus.isEmpty ? "open" : pinStatus,
                    ]
                }
                var summary: JSONObject = [
                    "batchId": id,
                    "status": status,
                    "pinCount": items.count,
                    "readBy": readBy.isEmpty ? NSNull() : readBy,
                    "readAt": readAt.isEmpty ? NSNull() : readAt,
                    "createdAt": createdAt,
                    "prompt": LocalInboxStore.prompt(id),
                    "source": source,
                    "hasThumbnail": hasExistingThumbnail(for: id),
                    "pins": pinSummaries,
                ]
                if !rawTitle.isEmpty { summary["title"] = rawTitle }
                if let sourceLabel, !sourceLabel.isEmpty { summary["sourceLabel"] = sourceLabel }
                if let pageUrl { summary["pageUrl"] = pageUrl }
                if !note.isEmpty { summary["note"] = note }
                if !targetName.isEmpty { summary["targetName"] = targetName }
                if let resolvedAt, !resolvedAt.isEmpty { summary["resolvedAt"] = resolvedAt }
                return summary
            }
        }

        func captureRecords(for batchID: String) -> [JSONObject] {
            var ordered = [String]()
            if let batch = batches[batchID] {
                if let first = batch["captureId"] as? String, !first.isEmpty { ordered.append(first) }
                if let list = batch["captureIds"] as? [String] { ordered.append(contentsOf: list) }
            }
            for pin in pins where Self.key(pin) == batchID {
                ordered.append(contentsOf: Self.ids(pin))
            }
            var seen = Set<String>()
            var records = [JSONObject]()
            for id in ordered where !id.isEmpty && seen.insert(id).inserted {
                if let record = captures[id] { records.append(record) }
            }
            let extra = captures.filter { Self.batch($0.value.string("batchId")) == batchID && !seen.contains($0.key) }
                .sorted { $0.value.string("createdAt") < $1.value.string("createdAt") }
            for (id, record) in extra where seen.insert(id).inserted {
                records.append(record)
            }
            return records
        }

        private func hasExistingThumbnail(for batchID: String) -> Bool {
            let records = captureRecords(for: batchID)
            guard !records.isEmpty else { return false }
            guard let imagesDirectory else { return true }
            return records.contains { record in
                let name = record.string("fileName")
                guard name.hasSuffix(".png"), !name.contains("/"), !name.contains("\0") else { return false }
                return FileManager.default.fileExists(atPath: imagesDirectory.appendingPathComponent(name).path)
            }
        }

        static func httpPageURL(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parts = URLComponents(string: trimmed),
                  let scheme = parts.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = parts.host, !host.isEmpty else { return nil }
            return trimmed
        }

        static func browserSourceLabel(url: String, title: String) -> String? {
            let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parts = URLComponents(string: trimmed), let host = parts.host, !host.isEmpty {
                let portSuffix = parts.port.flatMap { ($0 == 80 || $0 == 443) ? nil : ":\($0)" } ?? ""
                let cleanPath = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if cleanPath.isEmpty {
                    return host + portSuffix
                }
                let combined = "\(host)\(portSuffix)/\(cleanPath)"
                return combined.count > 48 ? String(combined.prefix(45)) + "…" : combined
            }
            return title.isEmpty ? nil : title
        }

        static func desktopSourceLabel(batch: JSONObject, url: String, title: String) -> String? {
            let app = batch.trimmed("appName")
            if !app.isEmpty { return app }
            if url.hasPrefix("desktop://") {
                let encoded = String(url.dropFirst("desktop://".count))
                let decoded = (encoded.removingPercentEncoding ?? encoded).trimmingCharacters(in: .whitespacesAndNewlines)
                if !decoded.isEmpty { return decoded.lowercased() == "mac" ? "Mac" : decoded }
            }
            if !title.isEmpty { return title }
            return "Mac"
        }

        static func batchNumber(_ key: String) -> Int {
            guard key.hasPrefix("#"), let n = Int(key.dropFirst()), n >= 0 else { return 0 }
            return n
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

        static func referencedCaptureIDs(pins: [JSONObject], batches: [String: JSONObject]) -> Set<String> {
            var kept = Set(pins.flatMap(Self.ids))
            for batch in batches.values {
                if let first = batch["captureId"] as? String, !first.isEmpty { kept.insert(first) }
                for id in batch["captureIds"] as? [String] ?? [] where !id.isEmpty { kept.insert(id) }
            }
            return kept
        }
    }

    private func rawRead() throws -> Snapshot {
        guard let data = try PrivateFile.read(file) else { return Snapshot(imagesDirectory: images) }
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
                        batches: batches, pins: pins, captures: captures, imagesDirectory: images)
    }

    private static func retentionActionNeeded(in snapshot: Snapshot, now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-retentionInterval)
        let groups = Dictionary(grouping: snapshot.pins, by: Snapshot.key)
        let keys = Set(groups.keys).union(snapshot.batches.keys)
        for key in keys {
            let batch = snapshot.batches[key]
            let group = groups[key] ?? []
            if group.isEmpty && batch?["shotStatus"] == nil { continue }
            let isOpen = batch?.string("shotStatus") == "open" || group.contains { $0.string("status") == "open" }
            if isOpen {
                if let last = lastActivityDate(batch: batch, pins: group), last < cutoff { return true }
            } else {
                if let resolved = resolvedDate(batch: batch, pins: group), resolved < cutoff { return true }
            }
        }
        return false
    }

    private static func lastActivityDate(batch: JSONObject?, pins: [JSONObject]) -> Date? {
        var dates = [Date]()
        if let batch {
            for field in ["updatedAt", "reopenedAt", "readAt", "resolvedAt", "createdAt"] {
                if let parsed = parseDate(batch.string(field)) { dates.append(parsed) }
            }
        }
        for pin in pins {
            for field in ["resolvedAt", "createdAt"] {
                if let parsed = parseDate(pin.string(field)) { dates.append(parsed) }
            }
        }
        return dates.max()
    }

    private static func resolvedDate(batch: JSONObject?, pins: [JSONObject]) -> Date? {
        var dates = [Date]()
        if let batch, let parsed = parseDate(batch.string("resolvedAt")) {
            dates.append(parsed)
        }
        for pin in pins {
            if let parsed = parseDate(pin.string("resolvedAt")) { dates.append(parsed) }
        }
        return dates.max() ?? lastActivityDate(batch: batch, pins: pins)
    }

    private func applyRetention(to store: inout Snapshot, now: Date) -> (changed: Bool, prunedFiles: [URL]) {
        let cutoff = now.addingTimeInterval(-Self.retentionInterval)
        let nowISO = now.ISO8601Format()
        let groups = Dictionary(grouping: store.pins, by: Snapshot.key)
        let keys = Set(groups.keys).union(store.batches.keys)
        var prunedBatches = Set<String>()
        var archivedBatches = Set<String>()

        for key in keys {
            let batch = store.batches[key]
            let group = groups[key] ?? []
            if group.isEmpty && batch?["shotStatus"] == nil {
                prunedBatches.insert(key)
                continue
            }
            let isOpen = batch?.string("shotStatus") == "open" || group.contains { $0.string("status") == "open" }
            if !isOpen {
                if let resolved = Self.resolvedDate(batch: batch, pins: group), resolved < cutoff {
                    prunedBatches.insert(key)
                }
            } else {
                if let last = Self.lastActivityDate(batch: batch, pins: group), last < cutoff {
                    archivedBatches.insert(key)
                }
            }
        }

        guard !prunedBatches.isEmpty || !archivedBatches.isEmpty else { return (false, []) }

        if !prunedBatches.isEmpty {
            store.pins.removeAll { prunedBatches.contains(Snapshot.key($0)) }
            for key in prunedBatches {
                store.batches.removeValue(forKey: key)
            }
        }

        if !archivedBatches.isEmpty {
            for index in store.pins.indices {
                let key = Snapshot.key(store.pins[index])
                guard archivedBatches.contains(key), store.pins[index].string("status") == "open" else { continue }
                store.pins[index]["status"] = "resolved"
                store.pins[index]["resolvedAt"] = nowISO
            }
            for key in archivedBatches {
                var batch = store.batches[key] ?? [:]
                if batch.isEmpty, let sample = groups[key]?.first {
                    batch = sample.fields("title", "url", "createdAt", "source")
                    batch["id"] = key
                    batch["origin"] = Self.origin(sample.string("url"))
                    batch["number"] = Snapshot.batchNumber(key)
                }
                if batch.string("shotStatus") == "open" {
                    batch["shotStatus"] = "resolved"
                }
                batch["resolvedAt"] = nowISO
                store.batches[key] = batch
            }
        }

        let files = pruneUnreferencedCaptures(in: &store)
        return (true, files)
    }

    private func pruneUnreferencedCaptures(in store: inout Snapshot) -> [URL] {
        let kept = Snapshot.referencedCaptureIDs(pins: store.pins, batches: store.batches)
        var files = [URL]()
        for (id, record) in store.captures where !kept.contains(id) {
            store.captures.removeValue(forKey: id)
            if let url = image(record) { files.append(url) }
        }
        let referencedBatches = Set(store.pins.map(Snapshot.key))
        for (id, batch) in store.batches where batch["shotStatus"] == nil && !referencedBatches.contains(id) {
            store.batches.removeValue(forKey: id)
        }
        return files
    }

    func read(now: Date = Date()) throws -> Snapshot {
        let snapshot = try rawRead()
        guard Self.retentionActionNeeded(in: snapshot, now: now) else { return snapshot }
        var removedFiles = [URL]()
        let updated: Snapshot = try locked {
            var latest = try rawRead()
            let (changed, files) = applyRetention(to: &latest, now: now)
            if changed {
                try PrivateFile.write(JSONSerialization.data(withJSONObject: latest.json), to: file)
                removedFiles = files
            }
            return latest
        }
        for url in removedFiles { try? FileManager.default.removeItem(at: url) }
        return updated
    }

    private func update(now: Date = Date(), _ change: (inout Snapshot) throws -> JSONObject) throws -> JSONObject {
        var removedFiles = [URL]()
        let reply = try locked {
            var store = try rawRead()
            let (_, retentionFiles) = applyRetention(to: &store, now: now)
            removedFiles.append(contentsOf: retentionFiles)
            let result = try change(&store)
            try PrivateFile.write(JSONSerialization.data(withJSONObject: store.json), to: file)
            return result
        }
        for url in removedFiles { try? FileManager.default.removeItem(at: url) }
        return reply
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
        "Check Foveo batch \(id) (get_pins)."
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
                var touchedBatches = Set<String>()
                for index in store.pins.indices {
                    let pin = store.pins[index]
                    guard pin.string("status") == "open", batch.isEmpty || Snapshot.key(pin) == batch,
                          ids.isEmpty || ids.contains(pin.string("id")) else { continue }
                    mark(&store.pins[index], "status")
                    resolved.append(pin.string("id"))
                    touchedBatches.insert(Snapshot.key(pin))
                }
                for key in touchedBatches where store.batches[key] != nil {
                    let stillOpen = store.pins.contains { Snapshot.key($0) == key && $0.string("status") == "open" }
                        || store.batches[key]?.string("shotStatus") == "open"
                    if !stillOpen {
                        store.batches[key]?["resolvedAt"] = now
                    }
                }
                var reply: JSONObject = ["resolvedIds": resolved, "resolvedShots": shots,
                                         "remainingOpen": store.pins.filter { $0.string("status") == "open" }.count]
                if !batch.isEmpty { reply["batchId"] = batch }
                return reply
            }
        }

        func thumbnailData(for rawBatchID: String, now: Date = Date()) throws -> Data? {
            let batch = Snapshot.batch(rawBatchID)
            guard !batch.isEmpty else { throw InboxError.invalid }
            let snapshot = try read(now: now)
            for record in snapshot.captureRecords(for: batch) {
                guard let url = image(record), let data = try PrivateFile.read(url),
                      data.starts(with: Self.pngHeader) else { continue }
                return data
            }
            return nil
        }

        func resolveBatch(_ rawBatchID: String, now: Date = Date()) throws -> JSONObject? {
            let batch = Snapshot.batch(rawBatchID)
            guard !batch.isEmpty else { throw InboxError.invalid }
            var found = false
            let reply = try update(now: now) { store in
                let hasPins = store.pins.contains { Snapshot.key($0) == batch }
                let hasBatch = store.batches[batch] != nil
                guard hasPins || hasBatch else { return [:] }
                found = true
                let nowISO = now.ISO8601Format()
                var resolvedIds = [String]()
                var resolvedShots = 0
                for index in store.pins.indices where Snapshot.key(store.pins[index]) == batch {
                    if store.pins[index].string("status") == "open" {
                        resolvedIds.append(store.pins[index].string("id"))
                    }
                    store.pins[index]["status"] = "resolved"
                    if store.pins[index].trimmed("resolvedAt").isEmpty {
                        store.pins[index]["resolvedAt"] = nowISO
                    }
                }
                if var record = store.batches[batch] {
                    if record.string("shotStatus") == "open" {
                        record["shotStatus"] = "resolved"
                        resolvedShots = 1
                    } else if !hasPins && record["shotStatus"] == nil {
                        record["shotStatus"] = "resolved"
                        resolvedShots = 1
                    }
                    if record.trimmed("resolvedAt").isEmpty || !resolvedIds.isEmpty || resolvedShots > 0 {
                        record["resolvedAt"] = nowISO
                    }
                    store.batches[batch] = record
                }
                return [
                    "ok": true,
                    "batchId": batch,
                    "resolvedIds": resolvedIds,
                    "resolvedShots": resolvedShots,
                    "remainingOpen": store.pins.filter { $0.string("status") == "open" }.count,
                ]
            }
            return found ? reply : nil
        }

        func reopenBatch(_ rawBatchID: String, now: Date = Date()) throws -> JSONObject? {
            let batch = Snapshot.batch(rawBatchID)
            guard !batch.isEmpty else { throw InboxError.invalid }
            var found = false
            let reply = try update(now: now) { store in
                let matchingIndices = store.pins.indices.filter { Snapshot.key(store.pins[$0]) == batch }
                let hasBatch = store.batches[batch] != nil
                guard !matchingIndices.isEmpty || hasBatch else { return [:] }
                found = true
                let nowISO = now.ISO8601Format()
                var reopenedPins = 0
                for index in matchingIndices {
                    if store.pins[index].string("status") != "open" { reopenedPins += 1 }
                    store.pins[index]["status"] = "open"
                    store.pins[index].removeValue(forKey: "resolvedAt")
                    store.pins[index].removeValue(forKey: "resolution")
                }
                if var record = store.batches[batch] {
                    if record["shotStatus"] != nil || matchingIndices.isEmpty {
                        record["shotStatus"] = "open"
                    }
                    record.removeValue(forKey: "resolvedAt")
                    record.removeValue(forKey: "resolution")
                    record["updatedAt"] = nowISO
                    store.batches[batch] = record
                }
                return [
                    "ok": true,
                    "batchId": batch,
                    "reopenedPins": reopenedPins,
                    "remainingOpen": store.pins.filter { $0.string("status") == "open" }.count,
                ]
            }
            return found ? reply : nil
        }

        func clearResolved(now: Date = Date()) throws -> JSONObject {
            var files = [URL]()
            let result = try update(now: now) { store in
                let groups = Dictionary(grouping: store.pins, by: Snapshot.key)
                let allKeys = Set(groups.keys).union(store.batches.keys)
                var resolvedKeys = Set<String>()
                for key in allKeys {
                    let batch = store.batches[key]
                    let group = groups[key] ?? []
                    let isOpen = batch?.string("shotStatus") == "open" || group.contains { $0.string("status") == "open" }
                    if !isOpen && (!group.isEmpty || batch != nil) {
                        resolvedKeys.insert(key)
                    }
                }
                let beforePins = store.pins.count
                store.pins.removeAll { resolvedKeys.contains(Snapshot.key($0)) }
                for key in resolvedKeys {
                    store.batches.removeValue(forKey: key)
                }
                files = pruneUnreferencedCaptures(in: &store)
                return [
                    "ok": true,
                    "clearedBatches": resolvedKeys.count,
                    "clearedPins": beforePins - store.pins.count,
                    "clearedCaptures": files.count,
                ]
            }
            for url in files { try? FileManager.default.removeItem(at: url) }
            return result
        }

        func clear(_ args: JSONObject) throws -> JSONObject {
            let batch = Snapshot.batch(args.string("batchId"))
            guard args["batchId"] == nil || !batch.isEmpty else { throw InboxError.invalid }
            var files = [URL]()
            let result = try update { store in
                let before = store.pins.count
                store.pins.removeAll { batch.isEmpty || Snapshot.key($0) == batch }
                if batch.isEmpty { store.batches.removeAll() } else { store.batches.removeValue(forKey: batch) }
                files = pruneUnreferencedCaptures(in: &store)
                var reply: JSONObject = ["clearedPins": before - store.pins.count, "clearedCaptures": files.count]
                if !batch.isEmpty { reply["batchId"] = batch }
                return reply
            }
            for url in files { try? FileManager.default.removeItem(at: url) }
            return result
        }
    }
