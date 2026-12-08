import Foundation

/// Checks JSON output against the subset of JSON Schema the task schemas use: type (incl. ["string","null"]),
/// properties / required / additionalProperties:false, items, enum, minItems/maxItems, minimum/maximum.
/// Used for backends that don't enforce the schema themselves (DeepSeek's json_object mode only guarantees
/// valid JSON). Returns the problems, at most `limit`, each with its path; empty = valid.
public enum JSONSchemaValidator {
    public static func problems(json: String, schema: String, limit: Int = 8) -> [String] {
        guard let data = json.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8), !data.isEmpty else { return ["$: empty output"] }
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return ["$: not valid JSON"] }
        guard let s = try? JSONSerialization.jsonObject(with: Data(schema.utf8)) else { return [] }
        var out: [String] = []
        check(value, s, "$", &out, limit)
        return out
    }

    static func typeName(_ v: Any) -> String {
        switch v {
        case is NSNull: return "null"
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return "boolean" }
            return n.doubleValue.rounded() == n.doubleValue ? "integer" : "number"
        case is String: return "string"
        case is [Any]: return "array"
        case is [String: Any]: return "object"
        default: return "unknown"
        }
    }

    static func matches(_ actual: String, _ want: String) -> Bool {
        actual == want || (want == "number" && actual == "integer")
    }

    static func check(_ v: Any, _ schema: Any, _ path: String, _ out: inout [String], _ limit: Int) {
        guard out.count < limit, let s = schema as? [String: Any] else { return }
        if let any = s["anyOf"] as? [Any] {
            let ok = any.contains { sub in var tmp: [String] = []; check(v, sub, path, &tmp, 1); return tmp.isEmpty }
            if !ok { out.append("\(path): matches none of anyOf") }
            return
        }
        let t = typeName(v)
        let types: [String] = (s["type"] as? [String]) ?? ((s["type"] as? String).map { [$0] } ?? [])
        if !types.isEmpty, !types.contains(where: { matches(t, $0) }) {
            out.append("\(path): expected \(types.joined(separator: " or ")), got \(t)"); return
        }
        if let e = s["enum"] as? [Any], !e.contains(where: { ($0 as AnyObject).isEqual(v) }) {
            out.append("\(path): \(String(describing: v).prefix(40)) not in \(e.map { "\($0)" }.joined(separator: "/"))")
        }
        if let n = v as? NSNumber, t != "boolean" {
            if let m = s["minimum"] as? Double, n.doubleValue < m { out.append("\(path): below minimum \(m)") }
            if let m = s["maximum"] as? Double, n.doubleValue > m { out.append("\(path): above maximum \(m)") }
        }
        if let obj = v as? [String: Any] {
            let props = s["properties"] as? [String: Any] ?? [:]
            for k in (s["required"] as? [String] ?? []) where obj[k] == nil { out.append("\(path): missing \"\(k)\"") }
            if (s["additionalProperties"] as? Bool) == false {
                for k in obj.keys.sorted() where props[k] == nil { out.append("\(path): unexpected \"\(k)\"") }
            }
            for k in obj.keys.sorted() { if let p = props[k], let x = obj[k] { check(x, p, "\(path).\(k)", &out, limit) } }
        }
        if let arr = v as? [Any] {
            if let m = s["minItems"] as? Int, arr.count < m { out.append("\(path): fewer than \(m) items") }
            if let m = s["maxItems"] as? Int, arr.count > m { out.append("\(path): more than \(m) items") }
            if let items = s["items"] { for (i, x) in arr.enumerated() { check(x, items, "\(path)[\(i)]", &out, limit) } }
        }
    }
}
