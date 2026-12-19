import Foundation
@testable import FoveoKit

/// Scripted loopback MCP client. The only page information available to
/// this client comes from tool replies. It never inspects the observer.
@MainActor
struct HandsChoicesClient {
    let tool: (String, JSONObject) async throws -> String

    struct Report {
        var comparison = "Could not check the note"
        var verified = [String]()
        var uncertain = true
    }

    func apply(_ goal: String, form: String, reference: String) async throws -> Report {
        var report = Report()
        guard !goal.isEmpty, !reference.isEmpty else { return report }
        let expect: JSONObject = ["target": ["role": "textbox", "name": "Notes"],
                                  "value": reference, "match": "exact", "within_ms": 0]
        let compare: JSONObject = ["do": "assert", "expect": expect]
        func run(_ steps: [JSONObject]) async throws -> JSONObject {
            let text = try await tool("hands_run", ["target": form, "request_id": UUID().uuidString,
                                      "intent": "Check the note before choosing form options",
                                      "finish": "none", "steps": steps, "pace": "fast"])
            return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONObject ?? [:]
        }
        let checked = try await run([compare])
        guard checked.string("status") == "done" else {
            if checked.string("reason") == "assert_failed", checked.string("context").contains("does not match") {
                report.comparison = "Different after normalization"
                report.uncertain = false
            }
            return report
        }
        report.comparison = "Matched after normalization"
        for (question, answer) in [("Gift wrap", "No"), ("Printed receipt", "Yes")] {
            let options = try await tool("hands_look", ["target": form, "find": answer, "match": "exact"])
            let lines = options.components(separatedBy: "\n").filter {
                $0.contains("radio \"\(answer)\"") && $0.contains("in group \"\(question)\"")
            }
            guard lines.count == 1, let line = lines.first, let start = line.range(of: "[g"),
                  let end = line[start.upperBound...].firstIndex(of: "]") else { return report }
            let ref = "g" + String(line[start.upperBound..<end])
            let press: JSONObject = ["do": "press", "target": ["ref": ref]]
            // Recheck the complete value in the same plan as each edit.
            let reply = try await run([compare, press])
            guard let steps = reply["steps"] as? [JSONObject], steps.count == 2,
                  steps.last?.string("status") == "ok" else { return report }
            // Stock Chromium can omit the checked bit. Require the page's
            // visible selection text even when the press was confirmed.
            let label = "\(question) selection: \(answer)"
            let read = try await tool("hands_look", ["target": form, "find": label, "match": "exact"])
            let selected = read.components(separatedBy: "\n").filter { $0.contains("text \"\(label)\"") }
            guard selected.count == 1 else { return report }
            report.verified.append(label)
        }
        report.uncertain = false
        return report
    }
}
