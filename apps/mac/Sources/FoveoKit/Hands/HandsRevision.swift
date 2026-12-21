import Foundation

/// A display-only snapshot of a sanitized outline. Element numbers are
/// stable within the executor, but never substitute for a generation ref.
struct HandsRevision {
    struct Row {
        let id: String
        let parent: String
        let line: String
        let text: String
    }

    let id = UUID().uuidString
    let scope: String
    let header: String
    let rows: [Row]

    init?(_ outline: HandsMacExecutor.Outline, scope: String) {
        guard !outline.partial, !outline.truncated else { return nil }
        let lines = outline.text.components(separatedBy: "\n")
        guard let header = lines.first, header.hasPrefix("window ") else { return nil }
        self.header = header
        self.scope = scope
        var rows = [Row]()
        var seen = Set<String>()
        var path = [(indent: Int, id: String)]()
        for line in lines.dropFirst() {
            // Modal boundaries, collapsed runs and ambiguous identities get
            // a complete look. Never infer a deletion from a partial walk.
            guard let match = line.firstMatch(of: #/\[g\d+:e(\d+)\]/#),
                  !line.contains(" ×") else { return nil }
            let id = String(match.output.1)
            guard seen.insert(id).inserted else { return nil }
            let indent = line.prefix { $0 == " " }.count
            while let last = path.last, last.indent >= indent { path.removeLast() }
            let text = line.replacingCharacters(in: match.range, with: "")
            rows.append(Row(id: id, parent: path.last?.id ?? "", line: line, text: text))
            path.append((indent, id))
        }
        self.rows = rows
    }

    func changes(from previous: Self?, budget: Int) -> String? {
        guard let previous, scope == previous.scope, header == previous.header else { return nil }
        guard rows.filter({ $0.text.contains("secure field:") }).map(\.id) ==
                previous.rows.filter({ $0.text.contains("secure field:") }).map(\.id) else { return nil }
        let old = Dictionary(uniqueKeysWithValues: previous.rows.map { ($0.id, $0) })
        let live = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        var lines = [String]()
        var lastParent = ""
        func show(_ op: String, _ row: Row, in source: [String: Row]) {
            if row.parent != lastParent {
                var parents = [String]()
                var next = source[row.parent]
                while let parent = next {
                    parents.append(live[parent.id]?.line ?? parent.text)
                    next = source[parent.parent]
                }
                lines.append(contentsOf: parents.reversed())
                lastParent = row.parent
            }
            lines.append(op + " " + (op == "-" ? row.text : row.line).trimmingCharacters(in: .whitespaces))
        }
        var prior = [String: String]()
        var last = [String: String]()
        for row in previous.rows {
            if live[row.id]?.parent != row.parent { show("-", row, in: old) }
            else {
                prior[row.id] = last[row.parent]
                last[row.parent] = row.id
            }
        }
        last.removeAll()
        for row in rows {
            guard let before = old[row.id], before.parent == row.parent else {
                show("+", row, in: live)
                continue
            }
            if before.text != row.text || last[row.parent] != prior[row.id] { show("~", row, in: live) }
            last[row.parent] = row.id
        }
        let result = lines.isEmpty ? "No visible change in the outline." : "Changed in the window:\n" + lines.joined(separator: "\n")
        return result.utf16.count < budget ? result : nil
    }
}
