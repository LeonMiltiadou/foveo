import Foundation
import Testing
@testable import FoveoKit

@Suite struct DiagnosticLogTests {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("foveo-diag-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func writesStructuredJSONWithPrivatePermissionsAndRotatesAcrossThreeFiles() throws {
        let root = try makeTempDir("rotate")
        defer { try? FileManager.default.removeItem(at: root) }

        let logsDir = root.appendingPathComponent("logs", isDirectory: true)
        let logger = DiagnosticFileLogger(directory: logsDir, fileName: "foveo.log", maxBytes: 768, maxFiles: 3)

        for i in 1...40 {
            logger.write(level: "info", subsystem: "bridge", event: "health.ok", fields: [
                "host": "127.0.0.1:47832",
                "seq": .int(i),
                "ms": .int(4),
            ])
        }
        logger.flush()

        let fm = FileManager.default
        let dirPerms = try #require(fm.attributesOfItem(atPath: logsDir.path)[.posixPermissions] as? Int)
        #expect((dirPerms & 0o777) == 0o700)

        let active = logsDir.appendingPathComponent("foveo.log")
        let rot1 = logsDir.appendingPathComponent("foveo.log.1")
        let rot2 = logsDir.appendingPathComponent("foveo.log.2")
        let rot3 = logsDir.appendingPathComponent("foveo.log.3")
        #expect(fm.fileExists(atPath: active.path))
        #expect(fm.fileExists(atPath: rot1.path))
        #expect(fm.fileExists(atPath: rot2.path))
        #expect(!fm.fileExists(atPath: rot3.path))

        let filePerms = try #require(fm.attributesOfItem(atPath: active.path)[.posixPermissions] as? Int)
        #expect((filePerms & 0o777) == 0o600)

        let recent = logger.recentLines(maxLines: 50)
        #expect(recent.count > 10)
        var seqs: [Int] = []
        for line in recent {
            let obj = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            #expect(obj["ts"] is String)
            #expect(obj["level"] as? String == "info")
            #expect(obj["subsystem"] as? String == "bridge")
            #expect(obj["event"] as? String == "health.ok")
            if let seq = obj["seq"] as? Int { seqs.append(seq) }
        }
        #expect(seqs == seqs.sorted())
        #expect(seqs.last == 40)
    }

    @Test func redactsSecretsHeadersURLParamsAndPrivateContentWhilePreservingBatchIDs() throws {
        let root = try makeTempDir("redact")
        defer { try? FileManager.default.removeItem(at: root) }

        let logger = DiagnosticFileLogger(directory: root.appendingPathComponent("logs", isDirectory: true))
        let bearerSecret = "sk-live-super-secret-value"
        let handsToken = "fvh_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let longHexNonce = "abcdef0123456789abcdef0123456789"
        let pairCode = "ABC-234"

        logger.write(level: "warn", subsystem: "capture", event: "send.ok", fields: [
            "batchId": "#42",
            "supplied": true,
            "configured": true,
            "token": .string(longHexNonce),
            "hasToken": true,
            "note": "PRIVATE_PIN_NOTE_SECRET",
            "title": "PRIVATE_PAGE_TITLE_SECRET",
            "text": "PRIVATE_DOM_TEXT_SECRET",
            "body": "PRIVATE_BODY_SECRET",
            "password": "PRIVATE_PASSWORD_SECRET",
            "redaction": "PRIVATE_REDACTION_SECRET",
            "reason": .string("Authorization: Bearer \(bearerSecret)"),
            "detailCookie": .string("Cookie: first=COOKIE_ONE_SECRET; second=COOKIE_TWO_SECRET"),
            "detailHands": .string("executor=\(handsToken) code=\(pairCode) nonce=\(longHexNonce)"),
            "detailURL": .string("https://user:pass@shop.example/pay?tok=QUERY_SECRET#FRAG_SECRET"),
            "detailDeepLink": .string("foveo://pair?url=https://hub.example&code=\(pairCode)"),
            "detailImage": .string("data:image/png;base64,AAAASECRETIMAGE"),
        ])
        logger.flush()

        let raw = try String(contentsOf: logger.fileURL, encoding: .utf8)
        let line = try #require(raw.split(whereSeparator: \.isNewline).first.map(String.init))
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])

        #expect(parsed["batchId"] as? String == "#42")
        #expect(parsed["supplied"] as? Bool == true)
        #expect(parsed["configured"] as? Bool == true)
        #expect(parsed["token"] == nil)
        #expect(parsed["hasToken"] == nil)
        #expect(parsed["note"] == nil)
        #expect(parsed["title"] == nil)
        #expect(parsed["text"] == nil)
        #expect(parsed["body"] == nil)
        #expect(parsed["password"] == nil)
        #expect(parsed["redaction"] == nil)

        for secret in [
            bearerSecret,
            handsToken,
            longHexNonce,
            pairCode,
            "PRIVATE_PIN_NOTE_SECRET",
            "PRIVATE_PAGE_TITLE_SECRET",
            "PRIVATE_DOM_TEXT_SECRET",
            "PRIVATE_BODY_SECRET",
            "PRIVATE_PASSWORD_SECRET",
            "PRIVATE_REDACTION_SECRET",
            "COOKIE_ONE_SECRET",
            "COOKIE_TWO_SECRET",
            "user:pass",
            "QUERY_SECRET",
            "FRAG_SECRET",
            "AAAASECRETIMAGE",
        ] {
            #expect(!raw.contains(secret), "Log unexpectedly contained secret: \(secret)")
        }
        #expect(raw.contains("https://shop.example/pay"))
        #expect(raw.contains("foveo://pair"))
    }

    @Test func survivesUnwritableLogPathWithoutCrashing() throws {
        let root = try makeTempDir("unwritable")
        defer { try? FileManager.default.removeItem(at: root) }

        let blockingFile = root.appendingPathComponent("logs")
        try Data("occupied".utf8).write(to: blockingFile)

        let logger = DiagnosticFileLogger(directory: blockingFile)
        logger.write(level: "info", subsystem: "app", event: "launch")
        logger.flush()

        #expect(logger.recentLines().isEmpty)
    }

    @MainActor @Test func buildsSecretSafeReportAndRespectsOutsideInertGate() throws {
        Outside.makeInert()
        let root = try makeTempDir("report")
        defer { try? FileManager.default.removeItem(at: root) }

        let logger = DiagnosticFileLogger(directory: root.appendingPathComponent("logs", isDirectory: true))
        logger.write(level: "info", subsystem: "bridge", event: "health.ok", fields: ["host": "127.0.0.1:47832"])
        logger.flush()

        let report = DiagnosticLog.buildReport(
            logger: logger,
            appVersion: AppVersion.format(version: "0.2.0", build: "142", commit: "57b67ac"),
            bridgeAddress: "https://user:pass@hub.example:8443/path?token=REPORT_QUERY_SECRET#REPORT_FRAG_SECRET",
            hubVersion: "0.2.0",
            handsEnabled: true
        )
        #expect(report.contains("Foveo for Mac Diagnostics"))
        #expect(report.contains("App: v0.2.0 (142 · 57b67ac)"))
        #expect(report.contains("Bridge: host=hub.example:8443, hub=v0.2.0"))
        #expect(report.contains("Hands: on"))
        #expect(report.contains("health.ok"))
        #expect(!report.contains("REPORT_QUERY_SECRET"))
        #expect(!report.contains("REPORT_FRAG_SECRET"))
        #expect(!report.contains("user:pass"))

        let blockedBefore = Outside.blocked.count
        DiagnosticLog.openLogsFolder()
        #expect(Outside.blocked.count == blockedBefore + 1)
        #expect(Outside.blocked.last == "finder")
    }

    @Test func suppressesDebugWritesByDefaultAndAllowsDebugWhenConfigured() throws {
        let root = try makeTempDir("level")
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(DiagnosticLog.Level.resolveMinimum(environment: [:]) == .info)
        #expect(DiagnosticLog.Level.resolveMinimum(environment: ["FOVEO_LOG_LEVEL": "debug"]) == .debug)
        #expect(DiagnosticLog.Level.resolveMinimum(environment: ["FOVEO_LOG_LEVEL": "WARN"]) == .warn)
        #expect(DiagnosticLog.Level.resolveMinimum(environment: ["FOVEO_LOG_LEVEL": "bogus"]) == .info)

        let infoLogger = DiagnosticFileLogger(
            directory: root.appendingPathComponent("info-logs", isDirectory: true),
            minimumLevel: .info
        )
        infoLogger.write(level: "debug", subsystem: "bridge", event: "health.ok")
        infoLogger.write(level: "info", subsystem: "app", event: "launch", fields: ["version": "0.2.0", "build": "142", "commit": "57b67ac"])
        infoLogger.flush()

        let infoLines = infoLogger.recentLines()
        #expect(infoLines.count == 1)
        #expect(infoLines[0].contains("\"event\":\"launch\""))
        #expect(infoLines[0].contains("\"build\":\"142\""))
        #expect(infoLines[0].contains("\"commit\":\"57b67ac\""))

        let debugLogger = DiagnosticFileLogger(
            directory: root.appendingPathComponent("debug-logs", isDirectory: true),
            minimumLevel: .debug
        )
        debugLogger.write(level: "debug", subsystem: "bridge", event: "health.ok")
        debugLogger.flush()

        let debugLines = debugLogger.recentLines()
        #expect(debugLines.count == 1)
        #expect(debugLines[0].contains("\"event\":\"health.ok\""))
    }
}
