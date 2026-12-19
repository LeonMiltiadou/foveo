import Foundation
@testable import FoveoKit

/// A scripted MCP client for one goal, with no access to the page, its
/// counters, the observer's expectations, or the native Accessibility tree.
@MainActor
struct HandsOrdersClient {
    let tool: (String, JSONObject) async throws -> String

    struct Answer {
        var missing = Set<String>()
        var pending = Set<String>()
        var uncertain: String?
    }

    /// The script handles the comparison and leaves the full list open.
    /// It uses the two lists returned by Hands to work out the answer.
    func compare(_ goal: String, address: URL, browser: String, reader: String) async throws -> Answer {
        var answer = Answer()
        guard !goal.isEmpty, browser != reader, address.isFileURL else {
            answer.uncertain = "No safe destination"
            return answer
        }
        func orders(_ text: String, pending: Bool) -> Set<String>? {
            let label = pending ? "Showing orders (pending): " : "Showing orders (all): "
            let lines = text.components(separatedBy: "\n").filter { $0.contains(label) }
            guard lines.count == 1, let line = lines.first, let range = line.range(of: label),
                  let end = line[range.upperBound...].firstIndex(of: "\"") else { return nil }
            let values = line[range.upperBound..<end].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            return values.isEmpty ? nil : Set(values)
        }
        func key(_ name: String) -> JSONObject { ["do": "key", "key": name] }
        func run(_ intent: String, _ steps: [JSONObject], read: Bool = false) async throws -> JSONObject {
            var args: JSONObject = ["request_id": UUID().uuidString, "target": browser, "intent": intent,
                                    "steps": steps, "pace": "fast", "finish": read ? "look" : "none"]
            if read { args["finish_find"] = "Showing orders" }
            let text = try await tool("hands_run", args)
            return try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONObject ?? [:]
        }
        func receipts(_ result: JSONObject) -> [JSONObject] { result["steps"] as? [JSONObject] ?? [] }
        func readingWindowIsActive() async throws -> Bool {
            let text = try await tool("hands_status", [:])
            let status = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? JSONObject
            let windows = status?["targets"] as? [JSONObject] ?? []
            return windows.contains { $0.string("id") == reader && $0["active"] as? Bool == true }
        }
        guard try await readingWindowIsActive() else {
            answer.uncertain = "Reading window unavailable"
            return answer
        }
        let opened = try await run("Open a new tab for the comparison", [key("Meta+t")])
        guard receipts(opened).first?.string("evidence") == "tab_opened" else {
            answer.uncertain = "New tab not confirmed"
            return answer
        }
        // Location already selects the address. A second Select All on
        // a blank tab adds a keyboard transition without selecting more.
        let typed = try await run("Enter the supplied address", [key("Meta+l"), ["do": "type", "text": address.absoluteString]])
        guard receipts(typed).last?.string("effect") == "confirmed" else {
            answer.uncertain = "Address not confirmed"
            return answer
        }
        let filter: JSONObject = ["role": "checkbox", "name": "Pending only"]
        let page = try await run("Read the complete list", [key("Enter"), ["do": "wait", "until": filter, "ms": 3000]], read: true)
        guard receipts(page).last?.string("status") == "ok", let all = orders(page.string("context"), pending: false) else {
            answer.uncertain = "Complete list unavailable"
            return answer
        }
        // A visible list label establishes which view is active even when
        // the browser does not publish an AX value for the checkbox.
        func change(pending: Bool) async throws -> Set<String>? {
            let visible = try await tool("hands_look", ["target": browser, "find": "Pending only"])
            let options = visible.components(separatedBy: "\n").filter { $0.contains("checkbox") && $0.contains("Pending only") }
            guard options.count == 1, !options[0].contains(pending ? " checked" : " unchecked") else { return nil }
            let readable = options[0].contains(pending ? " unchecked" : " checked")
            let step: JSONObject = readable ? ["do": "toggle", "target": filter, "on": pending]
                                            : ["do": "press", "target": filter]
            let result = try await run(pending ? "Read pending orders" : "Restore the complete list", [step], read: true)
            guard let receipt = receipts(result).first, receipt.string("status") == "ok" else { return nil }
            if readable {
                guard receipt.string("evidence") == "checked_changed" else { return nil }
            } else {
                guard result.string("status") == "unconfirmed", receipt.string("effect") == "sent",
                      receipt.string("verification") == "dispatch_only" else { return nil }
            }
            guard result["returned"] as? Bool == true else { return nil }
            return orders(result.string("context"), pending: pending)
        }
        guard let pending = try await change(pending: true), pending.isSubset(of: all), pending != all else {
            answer.uncertain = "Pending filter not confirmed"
            return answer
        }
        answer.pending = pending
        answer.missing = all.subtracting(pending)
        let restored = try await change(pending: false)
        if restored != all {
            answer.uncertain = "Full list not confirmed"
        } else {
            let inFront = try await readingWindowIsActive()
            if !inFront { answer.uncertain = "Return to reader not confirmed" }
        }
        return answer
    }
}
