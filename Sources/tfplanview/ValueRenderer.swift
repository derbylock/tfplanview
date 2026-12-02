import Foundation

/// Renders a resource's `before`/`after` objects (plus the `before_sensitive`,
/// `after_sensitive` and `after_unknown` flag trees from the plan JSON) as two
/// aligned HCL-style text documents. Both documents are then aligned by
/// `DocDiff` for the side-by-side view: unchanged attributes render identically
/// on both sides and simply become foldable context lines.
///
/// Rendering is bottom-up: every call returns the lines each side produces,
/// and an empty result means "nothing visible here" (so an attribute whose
/// value is null on both sides disappears, along with its braces). Each node
/// is visited exactly once.
enum ValueRenderer {

    struct DocPair {
        var oldLines: [String]
        var newLines: [String]
    }

    static func renderPair(old: JSONValue, new: JSONValue,
                           oldSensitive: JSONValue, newSensitive: JSONValue,
                           newUnknown: JSONValue) -> DocPair {
        var r = Renderer()
        let out = r.renderPair(key: nil, width: 0, old: old, new: new,
                               so: flag(oldSensitive), sn: flag(newSensitive),
                               ukn: flag(newUnknown), indent: 0)
        return DocPair(oldLines: out.old, newLines: out.new)
    }

    /// Convenience used by the detail view.
    static func render(resource: TfResource) -> DocPair {
        renderPair(old: resource.before, new: resource.after,
                   oldSensitive: resource.beforeSensitive,
                   newSensitive: resource.afterSensitive,
                   newUnknown: resource.afterUnknown)
    }

    // MARK: - Flags (sensitive / unknown trees mirroring the value structure)

    private enum Flag {
        case none, set, tree(JSONValue)

        subscript(key: String) -> Flag { child { $0.member(key) } }
        subscript(index: Int) -> Flag { child { $0.element(index) } }

        private func child(_ lookup: (JSONValue) -> JSONValue?) -> Flag {
            switch self {
            case .set: return .set
            case .none: return .none
            case .tree(let v):
                guard let c = lookup(v), !c.isNull, !c.isFalse else { return .none }
                return c.isTrue ? .set : .tree(c)
            }
        }

        var isSet: Bool { if case .set = self { return true }; return false }

        /// Keys this flag tree marks (unknown values are absent from `after`,
        /// so their attribute names only live in the flag tree).
        var keys: [String] {
            if case .tree(let v) = self { return (v.objectPairs ?? []).map { $0.key } }
            return []
        }
    }

    private static func flag(_ v: JSONValue) -> Flag {
        if v.isNull || v.isFalse { return .none }
        if v.isTrue { return .set }
        return .tree(v)
    }

    // MARK: - Renderer

    private struct Renderer {

        private func pad(_ indent: Int) -> String { String(repeating: " ", count: 2 * indent) }

        /// `key<pad> = value` or, for array elements, just `value`.
        private func assign(_ key: String?, _ width: Int, _ value: String) -> String {
            guard let key else { return value }
            let spaces = Swift.max(0, width - key.count)
            return key + String(repeating: " ", count: spaces) + " = " + value
        }

        // MARK: paired rendering (both sides at once)

        func renderPair(key: String?, width: Int,
                        old ov: JSONValue, new nv: JSONValue,
                        so: Flag, sn: Flag, ukn: Flag, indent: Int) -> (old: [String], new: [String]) {
            func line(_ value: String) -> String { pad(indent) + assign(key, width, value) }

            // An attribute computed by the provider: "(known after apply)".
            if ukn.isSet {
                var oldOut: [String] = []
                if !ov.isNull, !so.isSet {
                    oldOut = renderOne(ov, flag: .none, key: key, width: width, indent: indent)
                }
                return (oldOut, [line(so.isSet ? "(sensitive)" : "(known after apply)")])
            }

            // A whole sensitive attribute: its value is replaced on both sides.
            if so.isSet || sn.isSet {
                var a: [String] = [], b: [String] = []
                if !ov.isNull { a = [line("(sensitive)")] }
                if !nv.isNull { b = [line("(sensitive)")] }
                return (a, b)
            }

            let bothObjects = (ov.objectPairs != nil || ov.isNull) && (nv.objectPairs != nil || nv.isNull)
            if bothObjects {
                // Flag trees can mention attributes the values omit entirely
                // (unknown values are absent from `after`).
                let keys = unionKeys(ov, nv, extra: so.keys + sn.keys + ukn.keys)
                let childWidth = keys.map { $0.count }.max() ?? 0
                var oldKids: [String] = [], newKids: [String] = []
                for k in keys {
                    let pair = renderPair(key: k, width: childWidth,
                                          old: ov.member(k) ?? .null, new: nv.member(k) ?? .null,
                                          so: so[k], sn: sn[k], ukn: ukn[k], indent: indent + 1)
                    oldKids.append(contentsOf: pair.old)
                    newKids.append(contentsOf: pair.new)
                }
                return (objectBlock(key: key, width: width, indent: indent,
                                    oldHasObject: ov.objectPairs != nil, old: oldKids,
                                    newHasObject: nv.objectPairs != nil, new: newKids))
            }

            let bothArrays = (ov.arrayValue != nil || ov.isNull) && (nv.arrayValue != nil || nv.isNull)
            if bothArrays {
                let oldCount = ov.arrayValue?.count ?? 0
                let newCount = nv.arrayValue?.count ?? 0
                let count = Swift.max(oldCount, newCount)
                var oldKids: [String] = [], newKids: [String] = []
                for i in 0..<count {
                    let pair = renderPair(key: nil, width: 0,
                                          old: ov.element(i) ?? .null, new: nv.element(i) ?? .null,
                                          so: so[i], sn: sn[i], ukn: ukn[i], indent: indent + 1)
                    oldKids.append(contentsOf: pair.old)
                    newKids.append(contentsOf: pair.new)
                }
                return (arrayBlock(has: oldCount > 0, key: key, width: width, indent: indent, oldKids),
                        arrayBlock(has: newCount > 0, key: key, width: width, indent: indent, newKids))
            }

            // Leaf pair or type change: render each side independently.
            return (renderOne(ov, flag: .none, key: key, width: width, indent: indent),
                    renderOne(nv, flag: .none, key: key, width: width, indent: indent))
        }

        // MARK: one-sided rendering (the other side has no counterpart)

        func renderOne(_ v: JSONValue, flag f: Flag,
                       key: String?, width: Int, indent: Int) -> [String] {
            renderOneKey(key, width: width, v, f, indent: indent)
        }

        /// One-sided node (key == nil for array elements): lines or `[]` when invisible.
        private func renderOneKey(_ key: String?, width: Int, _ v: JSONValue,
                                  _ f: Flag, indent: Int) -> [String] {
            func line(_ value: String) -> String { pad(indent) + assign(key, width, value) }

            if f.isSet { return v.isNull ? [] : [line("(sensitive)")] }

            if v.objectPairs != nil {
                let keys = unionKeys(v, .null, extra: f.keys)
                let childWidth = keys.map { $0.count }.max() ?? 0
                var kids: [String] = []
                for k in keys {
                    kids.append(contentsOf: renderOneKey(k, width: childWidth,
                                                         v.member(k) ?? .null, f[k], indent: indent + 1))
                }
                if kids.isEmpty { return [line("{}")] }
                return [line("{")] + kids + [pad(indent) + "}"]
            }
            if v.arrayValue != nil {
                return arrayBlock(has: true, key: key, width: width, indent: indent,
                                  arrayKids(v, flag: f, count: v.arrayValue?.count ?? 0, indent: indent))
            }
            if case .string(let s) = v { return leafLines(s, key: key, width: width, indent: indent) }
            return v.isNull ? [] : [line(ValueRenderer.format(v))]
        }

        private func arrayKids(_ v: JSONValue, flag f: Flag, count: Int, indent: Int) -> [String] {
            var kids: [String] = []
            for i in 0..<count {
                kids.append(contentsOf: renderOneKey(nil, width: 0,
                                                     v.element(i) ?? .null, f[i], indent: indent + 1))
            }
            return kids
        }

        // MARK: block wrappers

        private func objectBlock(key: String?, width: Int, indent: Int,
                                 oldHasObject: Bool, old: [String],
                                 newHasObject: Bool, new: [String]) -> (old: [String], new: [String]) {
            func block(_ has: Bool, _ kids: [String]) -> [String] {
                if !kids.isEmpty {
                    return [pad(indent) + assign(key, width, "{")] + kids + [pad(indent) + "}"]
                }
                return has ? [pad(indent) + assign(key, width, "{}")] : []
            }
            return (block(oldHasObject, old), block(newHasObject, new))
        }

        private func arrayBlock(has: Bool, key: String?, width: Int, indent: Int, _ kids: [String]) -> [String] {
            if kids.isEmpty {
                return has ? [pad(indent) + assign(key, width, "[]")] : []
            }
            return [pad(indent) + assign(key, width, "[")] + kids + [pad(indent) + "]"]
        }

        // MARK: leaves

        private func leafLines(_ s: String, key: String?, width: Int, indent: Int) -> [String] {
            if s.contains("\n") {
                var out = [pad(indent) + assign(key, width, "<<-EOT")]
                for body in s.components(separatedBy: "\n") {
                    out.append(pad(indent + 1) + body)
                }
                out.append(pad(indent) + "EOT")
                return out
            }
            return [pad(indent) + assign(key, width, ValueRenderer.quote(s))]
        }

        private func unionKeys(_ old: JSONValue, _ new: JSONValue, extra: [String] = []) -> [String] {
            var seen = Set<String>()
            var out: [String] = []
            for p in (old.objectPairs ?? []) + (new.objectPairs ?? []) + extra.map({ (key: $0, value: JSONValue.null) })
            where !seen.contains(p.key) {
                seen.insert(p.key)
                out.append(p.key)          // both sides arrive key-sorted
            }
            return out
        }
    }

    // MARK: - Value formatting

    fileprivate static func format(_ v: JSONValue) -> String {
        switch v {
        case .null:        return "null"
        case .bool(let b): return b ? "true" : "false"
        case .number(let n):
            let d = n.doubleValue
            if d == d.rounded(), abs(d) < 1e15 { return String(format: "%.0f", d) }
            return "\(d)"
        case .string(let s):
            return quote(s)
        case .array:  return "[]"
        case .object: return "{}"
        }
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default: out.append(ch)
            }
        }
        out += "\""
        return out
    }
}
