import AppKit
import Foundation
import os

/// Sendable scalar field value for structured diagnostic log entries.
enum DiagnosticValue: Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)

    var jsonValue: Any? {
        switch self {
        case .string(let s): return s
        case .int(let i): return i
        case .double(let d): return d.isFinite ? d : nil
        case .bool(let b): return b
        }
    }
}

extension DiagnosticValue: ExpressibleByStringLiteral {
    init(stringLiteral value: String) { self = .string(value) }
}

extension DiagnosticValue: ExpressibleByIntegerLiteral {
    init(integerLiteral value: Int) { self = .int(value) }
}

extension DiagnosticValue: ExpressibleByFloatLiteral {
    init(floatLiteral value: Double) { self = .double(value) }
}

extension DiagnosticValue: ExpressibleByBooleanLiteral {
    init(booleanLiteral value: Bool) { self = .bool(value) }
}

/// Bounded, rotating, secret-safe local diagnostic file logger (`~/Library/Logs/Foveo/foveo.log`).
/// Directory is created `0700`, files `0600`, rotating up to `maxFiles` files of `maxBytes` each.
/// Never throws or interrupts app flows if the log directory is unwritable.
final class DiagnosticFileLogger: @unchecked Sendable {
    static let defaultMaxBytes = 2 * 1024 * 1024
    static let defaultMaxFiles = 3
    private static let maxStringLength = 160

    static let shared = DiagnosticFileLogger(
        directory: defaultLogsDirectory(),
        fileName: "foveo.log",
        maxBytes: defaultMaxBytes,
        maxFiles: defaultMaxFiles
    )

    static func defaultLogsDirectory() -> URL {
        let process = ProcessInfo.processInfo.processName.lowercased()
        if process.contains("xctest") || process.contains("testing-helper") {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("foveo-test-logs-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        }
        let folderName = AppIdentity.current.isDev ? "FoveoDev" : "Foveo"
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/\(folderName)", isDirectory: true)
    }

    let directory: URL
    let fileURL: URL
    let maxBytes: Int
    let maxFiles: Int
    let minimumLevel: DiagnosticLog.Level

    private let queue: DispatchQueue
    private let isoFormatter: ISO8601DateFormatter

    init(
        directory: URL,
        fileName: String = "foveo.log",
        maxBytes: Int = defaultMaxBytes,
        maxFiles: Int = defaultMaxFiles,
        minimumLevel: DiagnosticLog.Level? = nil
    ) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(fileName)
        self.maxBytes = max(512, maxBytes)
        self.maxFiles = max(1, maxFiles)
        self.minimumLevel = DiagnosticLog.Level.resolveMinimum(minimumLevel)
        self.queue = DispatchQueue(label: AppIdentity.current.queueLabel("diagnostics.\(UUID().uuidString)"), qos: .utility)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        self.isoFormatter = formatter
    }

    func write(level: String, subsystem: String, event: String, fields: [String: DiagnosticValue] = [:]) {
        let parsedLevel = DiagnosticLog.Level.parse(level) ?? .info
        guard parsedLevel.weight >= minimumLevel.weight else { return }
        let cleanSubsystem = Self.sanitizeString(subsystem)
        let cleanEvent = Self.sanitizeString(event)
        let now = Date()
        queue.async { [self] in
            let cleanFields = Self.sanitizeFields(fields)
            self.appendLine(now: now, level: level, subsystem: cleanSubsystem.isEmpty ? "app" : cleanSubsystem,
                            event: cleanEvent.isEmpty ? "event" : cleanEvent, fields: cleanFields)
        }
    }

    /// Waits for all queued writes to land on disk.
    func flush() {
        queue.sync {}
    }

    /// Reads the last `maxLines` non-empty lines across rotated files in chronological order.
    func recentLines(maxLines: Int = 200) -> [String] {
        let limit = max(1, min(10_000, maxLines))
        return queue.sync {
            let manager = FileManager.default
            var ordered: [URL] = []
            if maxFiles > 1 {
                for index in stride(from: maxFiles - 1, through: 1, by: -1) {
                    ordered.append(rotatedURL(index))
                }
            }
            ordered.append(fileURL)

            var collected: [String] = []
            for url in ordered {
                guard manager.fileExists(atPath: url.path),
                      let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                for rawLine in text.split(whereSeparator: \.isNewline) {
                    let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { collected.append(trimmed) }
                }
            }
            if collected.count <= limit { return collected }
            return Array(collected.suffix(limit))
        }
    }

    // MARK: Private I/O

    private func rotatedURL(_ index: Int) -> URL {
        directory.appendingPathComponent("\(fileURL.lastPathComponent).\(index)")
    }

    private func appendLine(now: Date, level: String, subsystem: String, event: String, fields: [String: Any]) {
        var record = fields
        record["ts"] = isoFormatter.string(from: now)
        record["level"] = level
        record["subsystem"] = subsystem
        record["event"] = event

        guard JSONSerialization.isValidJSONObject(record),
              var data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return
        }
        data.append(0x0A) // '\n'

        let manager = FileManager.default
        do {
            try ensureDirectory(manager)
            let createdFresh = rotateIfNeeded(nextBytes: data.count, manager: manager)
            if !manager.fileExists(atPath: fileURL.path) {
                let ok = manager.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
                guard ok else { return }
            }
            if createdFresh {
                try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // Diagnostic logging must never break runtime operations.
        }
    }

    private func ensureDirectory(_ manager: FileManager) throws {
        var isDir: ObjCBool = false
        if manager.fileExists(atPath: directory.path, isDirectory: &isDir) {
            if !isDir.boolValue {
                throw CocoaError(.fileWriteUnknown)
            }
            return
        }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private func rotateIfNeeded(nextBytes: Int, manager: FileManager) -> Bool {
        guard manager.fileExists(atPath: fileURL.path) else { return true }
        let currentSize = (try? manager.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        guard currentSize + nextBytes > maxBytes else { return false }

        if maxFiles <= 1 {
            try? manager.removeItem(at: fileURL)
            return true
        }

        for index in stride(from: maxFiles - 1, through: 1, by: -1) {
            let src = index == 1 ? fileURL : rotatedURL(index - 1)
            let dst = rotatedURL(index)
            if index == maxFiles - 1 {
                try? manager.removeItem(at: dst)
            }
            if manager.fileExists(atPath: src.path) {
                try? manager.moveItem(at: src, to: dst)
            }
        }
        return true
    }

    // MARK: Sanitization & Redaction

    private static let forbiddenExactKeys: Set<String> = [
        "code", "note", "text", "body", "title", "prompt", "value", "input",
        "html", "dom", "selector", "cookie", "cookies", "header", "headers",
        "query", "search", "fragment",
    ]
    private static let forbiddenKeyPartRE = try! NSRegularExpression(
        pattern: "(token|secret|pass(word|wd)?|cookie|auth(orization)?|nonce|pair(ing)?[-_]?code|challenge|proof|sig(nature)?|credential|api[-_]?key|outer[-_]?html|inner[-_]?text|pin[-_]?note|user[-_]?note|screenshot|data[-_]?url|redaction|form[-_]?input)",
        options: [.caseInsensitive]
    )
    private static let canonicalBatchIDRE = try! NSRegularExpression(pattern: "^#[1-9][0-9]*$")
    private static let controlCharsRE = try! NSRegularExpression(pattern: "[\\r\\n\\t\\x00-\\x1f\\x7f]+")
    private static let dataImageRE = try! NSRegularExpression(pattern: "data:image/[^,\\s]+,[^\\s\"']+", options: [.caseInsensitive])
    private static let urlRE = try! NSRegularExpression(pattern: "\\b(?:https?|foveo)://[^\\s\"'<>]+", options: [.caseInsensitive])
    private static let headerSecretRE = try! NSRegularExpression(
        pattern: "\\b(x-foveo-token|x-pin-token|authorization|cookie)\\s*[:=].*",
        options: [.caseInsensitive]
    )
    private static let bearerRE = try! NSRegularExpression(pattern: "\\bBearer\\s+\\S+", options: [.caseInsensitive])
    private static let handsTokenRE = try! NSRegularExpression(pattern: "\\bfvh_[a-f0-9]+\\b", options: [.caseInsensitive])
    private static let pairCodeRE = try! NSRegularExpression(pattern: "\\b[A-HJ-NP-Z2-9]{3}-[A-HJ-NP-Z2-9]{3}\\b")
    private static let longHexSecretRE = try! NSRegularExpression(pattern: "\\b[a-f0-9]{24,}\\b", options: [.caseInsensitive])
    private static let queryOrFragmentRE = try! NSRegularExpression(pattern: "[?#][^\\s\"'<>]+")

    static func isForbiddenKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        if forbiddenExactKeys.contains(lower) { return true }
        let range = NSRange(location: 0, length: key.utf16.count)
        return forbiddenKeyPartRE.firstMatch(in: key, range: range) != nil
    }

    static func safeHost(from url: URL?) -> String? {
        guard let url, let host = url.host, !host.isEmpty else { return nil }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    static func safeHost(from address: String?) -> String? {
        guard let address, let url = URL(string: address) else { return nil }
        return safeHost(from: url)
    }

    static func sanitizeString(_ raw: String) -> String {
        var out = replace(controlCharsRE, in: raw, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty else { return "" }
        out = replace(dataImageRE, in: out, with: "[redacted-image]")
        out = stripURLSecrets(in: out)
        out = replace(headerSecretRE, in: out, with: "$1=[redacted]")
        out = replace(bearerRE, in: out, with: "Bearer [redacted]")
        out = replace(handsTokenRE, in: out, with: "[redacted]")
        out = replace(pairCodeRE, in: out, with: "[redacted]")
        out = replace(longHexSecretRE, in: out, with: "[redacted]")
        out = replace(queryOrFragmentRE, in: out, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if out.count > maxStringLength {
            out = String(out.prefix(maxStringLength))
        }
        return out
    }

    static func sanitizeFields(_ fields: [String: DiagnosticValue]) -> [String: Any] {
        var clean: [String: Any] = [:]
        for (key, value) in fields {
            guard !key.isEmpty, key != "ts", key != "level", key != "subsystem", key != "event" else { continue }
            guard !isForbiddenKey(key) else { continue }
            switch value {
            case .bool(let b):
                clean[key] = b
            case .int(let i):
                clean[key] = i
            case .double(let d):
                if d.isFinite { clean[key] = d }
            case .string(let s):
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if key == "batchId" {
                    let range = NSRange(location: 0, length: trimmed.utf16.count)
                    if canonicalBatchIDRE.firstMatch(in: trimmed, range: range) != nil {
                        clean[key] = trimmed
                        continue
                    }
                }
                let sanitized = sanitizeString(s)
                if !sanitized.isEmpty { clean[key] = sanitized }
            }
        }
        return clean
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(location: 0, length: text.utf16.count)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static func stripURLSecrets(in text: String) -> String {
        let ns = text as NSString
        let matches = urlRE.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = text
        for match in matches.reversed() {
            let raw = ns.substring(with: match.range)
            let stripped: String
            if let comps = URLComponents(string: raw), let scheme = comps.scheme, let host = comps.host {
                let portPart = comps.port.map { ":\($0)" } ?? ""
                stripped = "\(scheme)://\(host)\(portPart)\(comps.path)"
            } else {
                stripped = raw.split(separator: "?", maxSplits: 1).first
                    .flatMap { $0.split(separator: "#", maxSplits: 1).first }
                    .map(String.init) ?? ""
            }
            if let swiftRange = Range(match.range, in: result) {
                result.replaceSubrange(swiftRange, with: stripped)
            }
        }
        return result
    }
}

/// Unified entry point for Mac app diagnostics: mirrors key events to Apple's unified log (`os.Logger`)
/// and the bounded rotating file (`~/Library/Logs/Foveo/foveo.log`).
enum DiagnosticLog {
    enum Level: String, Sendable {
        case debug, info, notice, warn, error

        var weight: Int {
            switch self {
            case .debug: return 10
            case .info: return 20
            case .notice: return 25
            case .warn: return 30
            case .error: return 40
            }
        }

        static func parse(_ raw: String?) -> Level? {
            guard let normalized = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !normalized.isEmpty else { return nil }
            return Level(rawValue: normalized)
        }

        static func resolveMinimum(
            _ override: Level? = nil,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> Level {
            if let override { return override }
            return parse(environment["FOVEO_LOG_LEVEL"]) ?? .info
        }
    }

    static var logsDirectory: URL { DiagnosticFileLogger.shared.directory }
    static var fileURL: URL { DiagnosticFileLogger.shared.fileURL }

    static func debug(_ subsystem: String, _ event: String, _ fields: [String: DiagnosticValue] = [:]) {
        record(.debug, subsystem, event, fields)
    }

    static func info(_ subsystem: String, _ event: String, _ fields: [String: DiagnosticValue] = [:]) {
        record(.info, subsystem, event, fields)
    }

    static func notice(_ subsystem: String, _ event: String, _ fields: [String: DiagnosticValue] = [:]) {
        record(.notice, subsystem, event, fields)
    }

    static func warn(_ subsystem: String, _ event: String, _ fields: [String: DiagnosticValue] = [:]) {
        record(.warn, subsystem, event, fields)
    }

    static func error(_ subsystem: String, _ event: String, _ fields: [String: DiagnosticValue] = [:]) {
        record(.error, subsystem, event, fields)
    }

    static func record(_ level: Level, _ subsystem: String, _ event: String, _ fields: [String: DiagnosticValue] = [:]) {
        DiagnosticFileLogger.shared.write(level: level.rawValue, subsystem: subsystem, event: event, fields: fields)
        let logger = osLogger(for: subsystem)
        let cleanEvent = DiagnosticFileLogger.sanitizeString(event)
        let cleanFields = DiagnosticFileLogger.sanitizeFields(fields)
        let suffix = cleanFields.keys.sorted().map { "\($0)=\(cleanFields[$0]!)" }.joined(separator: " ")
        let line = suffix.isEmpty ? cleanEvent : "\(cleanEvent) \(suffix)"
        switch level {
        case .debug: logger.debug("\(line, privacy: .public)")
        case .info: logger.info("\(line, privacy: .public)")
        case .notice, .warn: logger.notice("\(line, privacy: .public)")
        case .error: logger.error("\(line, privacy: .public)")
        }
    }

    static func flush() {
        DiagnosticFileLogger.shared.flush()
    }

    private static func osLogger(for subsystem: String) -> Logger {
        switch subsystem {
        case "capture": return Log.capture
        case "bridge", "pairing": return Log.bridge
        case "hands": return Log.hands
        case "library": return Log.library
        case "actions": return Log.actions
        case "keys": return Log.keys
        case "editor": return Log.editor
        case "stack": return Log.stack
        default: return Log.app
        }
    }

    /// Builds a secret-safe diagnostic snapshot suitable for pasting into a bug report.
    static func buildReport(
        logger: DiagnosticFileLogger = .shared,
        appVersion: String? = AppVersion.display() ?? AppVersion.current(),
        bridgeAddress: String? = nil,
        hubVersion: String? = nil,
        handsEnabled: Bool? = nil,
        maxLines: Int = 150
    ) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        let versionText = DiagnosticFileLogger.sanitizeString(appVersion ?? "unknown")
        let macOSVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let bridgeHost = DiagnosticFileLogger.safeHost(from: bridgeAddress) ?? "unconfigured"
        var bridgeParts = ["host=\(bridgeHost)"]
        if let hubVersion, !hubVersion.isEmpty {
            let safeHub = DiagnosticFileLogger.sanitizeString(hubVersion)
            if !safeHub.isEmpty { bridgeParts.append("hub=v\(safeHub)") }
        }
        let handsLabel = handsEnabled.map { $0 ? "on" : "off" } ?? "unknown"
        let lines = logger.recentLines(maxLines: maxLines)

        var output = [
            "Foveo for Mac Diagnostics",
            "Generated: \(formatter.string(from: Date()))",
            "App: v\(versionText.isEmpty ? "unknown" : versionText)",
            "macOS: \(macOSVersion)",
            "Bridge: \(bridgeParts.joined(separator: ", "))",
            "Hands: \(handsLabel)",
            "Log file: \(logger.fileURL.lastPathComponent)",
            "",
            "Events (\(lines.count)):",
        ]
        if lines.isEmpty {
            output.append("(none)")
        } else {
            output.append(contentsOf: lines)
        }
        return output.joined(separator: "\n") + "\n"
    }

    /// Opens `~/Library/Logs/Foveo` in Finder (selecting `foveo.log` when present).
    @MainActor
    static func openLogsFolder() {
        guard Outside.allows("finder") else { return }
        let manager = FileManager.default
        if !manager.fileExists(atPath: logsDirectory.path) {
            try? manager.createDirectory(at: logsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logsDirectory.path)
        }
        if manager.fileExists(atPath: fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        } else {
            NSWorkspace.shared.open(logsDirectory)
        }
    }

    /// Copies the secret-safe diagnostics report to the clipboard.
    @MainActor
    @discardableResult
    static func copyDiagnosticsToClipboard(
        appVersion: String? = AppVersion.display() ?? AppVersion.current(),
        bridgeAddress: String? = BridgeSettings.address,
        hubVersion: String? = nil,
        handsEnabled: Bool? = HandsPolicyStore(directory: LocalInboxStore.directory).enabled
    ) -> String {
        let report = buildReport(
            appVersion: appVersion,
            bridgeAddress: bridgeAddress,
            hubVersion: hubVersion,
            handsEnabled: handsEnabled
        )
        let pasteboard: NSPasteboard = AppIdentity.current.pasteboardName.map { NSPasteboard(name: .init($0)) } ?? .general
        pasteboard.clearContents()
        pasteboard.setString(report, forType: .string)
        return report
    }
}
