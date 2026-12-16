import Foundation

/// Checks a Hands envelope against the one schema and fills its defaults, with the same rules the
/// generator gives the Node hub's zod schemas: strict objects, defaults on missing fields, the first
/// union branch that fits, string lengths in UTF-16 units. A field either hub refuses, both refuse.
enum HandsValidator {
    struct Failure: Error, CustomStringConvertible {
        let issues: [String]
        var description: String { issues.prefix(5).joined(separator: "; ") }
    }

    private static let document: JSONObject = {
        let data = Data(HandsSchemaDocument.json.utf8)
        return (try? JSONSerialization.jsonObject(with: data)) as? JSONObject ?? [:]
    }()

    static var defs: JSONObject { document["defs"] as? JSONObject ?? [:] }
    static var rules: JSONObject { document["rules"] as? JSONObject ?? [:] }
    static var events: [String] { document["events"] as? [String] ?? [] }
    static var limits: JSONObject { rules["limits"] as? JSONObject ?? [:] }

    private static var patterns = [String: NSRegularExpression]()
    private static let patternLock = NSLock()

    /// The value with its defaults filled in, or every reason it does not fit (first five).
    static func parse(_ def: String, _ value: Any?) throws -> Any {
        guard let node = defs[def] as? JSONObject else { throw Failure(issues: ["unknown definition \(def)"]) }
        var issues = [String]()
        guard let out = check(node, value, path: "", issues: &issues), issues.isEmpty else {
            throw Failure(issues: issues.isEmpty ? ["body: Invalid input"] : issues)
        }
        return out
    }

    static func object(_ def: String, _ value: Any?) throws -> JSONObject {
        guard let object = try parse(def, value) as? JSONObject else { throw Failure(issues: ["body: Expected object"]) }
        return object
    }

    static func isBool(_ value: Any?) -> Bool {
        guard let value = value as? NSNumber else { return false }
        return CFGetTypeID(value) == CFBooleanGetTypeID()
    }

    static func number(_ value: Any?) -> Double? {
        guard let value = value as? NSNumber, !isBool(value) else { return nil }
        return value.doubleValue
    }

    private static func regex(_ pattern: String) -> NSRegularExpression? {
        patternLock.lock()
        defer { patternLock.unlock() }
        if let cached = patterns[pattern] { return cached }
        let compiled = try? NSRegularExpression(pattern: pattern)
        patterns[pattern] = compiled
        return compiled
    }

    private static func label(_ path: String) -> String { path.isEmpty ? "body" : path }

    private static func resolve(_ node: JSONObject) -> JSONObject {
        guard let ref = node["$ref"] as? String, let name = ref.split(separator: "/").last,
              let target = defs[String(name)] as? JSONObject else { return node }
        var merged = target
        // A default or description beside the $ref belongs to the use, not the definition.
        for (key, value) in node where key != "$ref" { merged[key] = value }
        return merged
    }

    /// Nil when the value does not fit; issues says why.
    private static func check(_ raw: JSONObject, _ value: Any?, path: String, issues: inout [String]) -> Any? {
        let node = resolve(raw)
        if value == nil || value is NSNull, node["default"] != nil, value == nil {
            return node["default"].flatMap { $0 is NSNull ? NSNull() : $0 }
        }
        if let constant = node["const"] {
            guard let value, (value as? String) == (constant as? String) else {
                issues.append("\(label(path)): Invalid literal value"); return nil
            }
            return value
        }
        if let branches = (node["oneOf"] ?? node["anyOf"]) as? [JSONObject] {
            if let discriminator = (node["discriminator"] as? JSONObject)?["propertyName"] as? String {
                guard let object = value as? JSONObject, let tag = object[discriminator] as? String else {
                    issues.append("\(label(path)): Invalid discriminator value"); return nil
                }
                for branch in branches {
                    let target = resolve(branch)
                    let props = target["properties"] as? JSONObject ?? [:]
                    if let field = props[discriminator] as? JSONObject, field["const"] as? String == tag {
                        guard let out = check(branch, value, path: path, issues: &issues) else { return nil }
                        // x-expectValueNeedsTarget: a step's expect.value reads one control, so a step with no
                        // target names it in expect.target (otherwise it would read whatever has focus).
                        if let message = node["x-expectValueNeedsTarget"] as? String, let step = out as? JSONObject,
                           let expect = step["expect"] as? JSONObject, expect["value"] != nil, step["target"] == nil, expect["target"] == nil {
                            issues.append("\(path.isEmpty ? "" : path + ".")expect.value: \(message)")
                            return nil
                        }
                        return out
                    }
                }
                issues.append("\(label(path)).\(discriminator): Invalid discriminator value")
                return nil
            }
            for branch in branches {
                var scratch = [String]()
                if let out = check(branch, value, path: path, issues: &scratch), scratch.isEmpty { return out }
            }
            issues.append("\(label(path)): Invalid input")
            return nil
        }
        guard let value else { issues.append("\(label(path)): Required"); return nil }
        var type = node["type"]
        if let types = type as? [String] {
            if value is NSNull, types.contains("null") { return NSNull() }
            type = types.first
        }
        switch type as? String {
        case "string":
            guard let text = value as? String else { issues.append("\(label(path)): Expected string"); return nil }
            if let choices = node["enum"] as? [String], !choices.contains(text) {
                issues.append("\(label(path)): Invalid enum value"); return nil
            }
            let length = text.utf16.count
            if let min = node["minLength"] as? Int, length < min { issues.append("\(label(path)): Too short"); return nil }
            if let max = node["maxLength"] as? Int, length > max { issues.append("\(label(path)): Too long"); return nil }
            if let pattern = node["pattern"] as? String {
                guard let compiled = regex(pattern),
                      compiled.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else {
                    issues.append("\(label(path)): Invalid"); return nil
                }
            }
            return text
        case "integer", "number":
            guard let number = number(value), number.isFinite else { issues.append("\(label(path)): Expected number"); return nil }
            if type as? String == "integer", number.rounded() != number { issues.append("\(label(path)): Expected integer"); return nil }
            if let min = self.number(node["minimum"]), number < min { issues.append("\(label(path)): Too small"); return nil }
            if let max = self.number(node["maximum"]), number > max { issues.append("\(label(path)): Too big"); return nil }
            return value
        case "boolean":
            guard isBool(value) else { issues.append("\(label(path)): Expected boolean"); return nil }
            return value
        case "array":
            guard let items = value as? [Any] else { issues.append("\(label(path)): Expected array"); return nil }
            if let min = node["minItems"] as? Int, items.count < min { issues.append("\(label(path)): Too few items"); return nil }
            if let max = node["maxItems"] as? Int, items.count > max { issues.append("\(label(path)): Too many items"); return nil }
            guard let item = node["items"] as? JSONObject else { return items }
            var out = [Any]()
            for (index, element) in items.enumerated() {
                guard let checked = check(item, element, path: "\(path.isEmpty ? "" : path + ".")\(index)", issues: &issues) else { return nil }
                out.append(checked)
            }
            return out
        case "object":
            guard let object = value as? JSONObject else { issues.append("\(label(path)): Expected object"); return nil }
            guard let properties = node["properties"] as? JSONObject else { return object }
            let required = Set(node["required"] as? [String] ?? [])
            var out = JSONObject()
            var ok = true
            for key in object.keys where properties[key] == nil {
                issues.append("\(label(path)): Unrecognized key \"\(key)\""); ok = false
            }
            for (key, spec) in properties {
                guard let prop = spec as? JSONObject else { continue }
                let child = "\(path.isEmpty ? "" : path + ".")\(key)"
                if let present = object[key] {
                    guard let checked = check(prop, present, path: child, issues: &issues) else { ok = false; continue }
                    out[key] = checked
                } else if let fallback = prop["default"] ?? resolve(prop)["default"] {
                    out[key] = fallback
                } else if required.contains(key) {
                    issues.append("\(child): Required"); ok = false
                }
            }
            if let min = node["minProperties"] as? Int, object.count < min {
                issues.append("\(label(path)): Expected at least \(min) fields"); ok = false
            }
            // x-exactlyOne: exactly one of these fields is present (open takes a url or an app, never both).
            if let keys = node["x-exactlyOne"] as? [String], keys.filter({ object[$0] != nil }).count != 1 {
                issues.append("\(label(path)): Expected exactly one of \(keys.joined(separator: ", "))"); ok = false
            }
            return ok ? out : nil
        default:
            return value
        }
    }
}
