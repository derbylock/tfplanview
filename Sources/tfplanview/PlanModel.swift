import Foundation

// MARK: - Plan domain model

/// What terraform is going to do to a resource.
enum TfAction: Hashable {
    case created      // +
    case updated      // ~ in-place
    case replaced     // -/+ destroy and re-create
    case destroyed    // -
    case read         // data source read during apply
    case drift        // changed outside of Terraform
    case outputs      // pseudo-node holding output changes
}

/// One planned resource change (or drift entry, or the Outputs pseudo-node).
/// Holds the raw JSON so the detail view can render the two panes on demand.
struct TfResource {
    let id: String              // unique tree id (address + suffix for drift)
    let address: String         // terraform address, e.g. module.x.aws_y.z["k"]
    let action: TfAction
    let typeName: String?
    let name: String?
    let before: JSONValue
    let after: JSONValue
    let beforeSensitive: JSONValue
    let afterSensitive: JSONValue
    let afterUnknown: JSONValue
    /// Attributes terraform says force a replacement (from `replace_paths`),
    /// pretty-printed, e.g. ["instance_type", "triggers[0].value"].
    var replaceReasons: [String] = []
    /// Human-readable `action_reason` for replacements (tainted, immutable…).
    var actionReason: String? = nil
}

/// Everything the GUI needs after a successful parse.
struct PlanModel {
    var resources: [TfResource] = []
    var drift: [TfResource] = []
    var outputs: TfResource?
    var terraformVersion: String?

    var allResources: [TfResource] {
        var all = resources
        all.append(contentsOf: drift)
        if let o = outputs { all.append(o) }
        return all
    }

    var changedCount: Int { allResources.count }

    /// "Plan: 3 to add, 3 to change, 0 to destroy." style summary.
    var summary: String {
        var add = 0, change = 0, destroy = 0
        for r in resources where r.action != .outputs {
            switch r.action {
            case .created: add += 1
            case .destroyed: destroy += 1
            case .updated, .replaced, .read: change += 1
            case .drift, .outputs: break
            }
        }
        var text = "Plan: \(add) to add, \(change) to change, \(destroy) to destroy."
        if !drift.isEmpty {
            text += " (\(drift.count) drifted)"
        }
        return text
    }
}

// MARK: - Parsing `terraform show -json` output

enum PlanJSON {

    enum ParseError: Error, CustomStringConvertible {
        case notJSON(String), noRoot(String)

        var description: String {
            switch self {
            case .notJSON(let why): return "The plan JSON could not be read: \(why)"
            case .noRoot(let why): return "Unexpected plan JSON structure: \(why)"
            }
        }
    }

    static func parse(data: Data) throws -> PlanModel {
        let root: Any?
        do {
            root = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw ParseError.notJSON(error.localizedDescription)
        }
        guard let dict = root as? [String: Any?] else {
            throw ParseError.noRoot("top level is not an object")
        }

        var model = PlanModel()
        model.terraformVersion = dict["terraform_version"] as? String

        // Resource changes (skip no-op entries — they are unchanged resources).
        if let changes = dict["resource_changes"] as? [[String: Any?]] {
            for c in changes {
                guard let action = action(from: c), c["mode"] as? String == "managed" else { continue }
                model.resources.append(resource(from: c, action: action))
            }
        }

        // Resources that changed outside of Terraform.
        if let drift = dict["resource_drift"] as? [[String: Any?]] {
            for d in drift {
                model.drift.append(resource(from: d, action: .drift, idSuffix: "#drift"))
            }
        }

        // Output changes, merged into one pseudo-resource rendered as a document pair.
        if let outs = dict["output_changes"] as? [String: Any?] {
            var before: [(key: String, value: JSONValue)] = []
            var after: [(key: String, value: JSONValue)] = []
            var bSens: [(key: String, value: JSONValue)] = []
            var aSens: [(key: String, value: JSONValue)] = []
            var aUnk: [(key: String, value: JSONValue)] = []

            for (name, raw) in outs.sorted(by: { $0.key < $1.key }) {
                guard let entry = raw as? [String: Any?] else { continue }
                let actions = (entry["actions"] as? [String]) ?? []
                if actions.isEmpty || actions == ["no-op"] { continue }
                before.append((name, JSONValue.from(unwrap(entry["before"]))))
                after.append((name, JSONValue.from(unwrap(entry["after"]))))
                bSens.append((name, JSONValue.from(unwrap(entry["before_sensitive"]))))
                aSens.append((name, JSONValue.from(unwrap(entry["after_sensitive"]))))
                aUnk.append((name, JSONValue.from(unwrap(entry["after_unknown"]))))
            }

            if !before.isEmpty {
                model.outputs = TfResource(id: "__outputs__", address: "Changes to Outputs",
                                           action: .outputs, typeName: nil, name: nil,
                                           before: .object(before), after: .object(after),
                                           beforeSensitive: .object(bSens),
                                           afterSensitive: .object(aSens),
                                           afterUnknown: .object(aUnk))
            }
        }

        return model
    }

    // MARK: - Helpers

    private static func action(from entry: [String: Any?]) -> TfAction? {
        guard let change = entry["change"] as? [String: Any?],
              let actions = change["actions"] as? [String] else { return nil }
        if actions.contains("create") && actions.contains("delete") { return .replaced }
        switch actions {
        case ["create"]:  return .created
        case ["delete"]:  return .destroyed
        case ["update"]:  return .updated
        case ["read"]:    return .read
        case ["forget"]:  return .destroyed
        case ["no-op"]:   return nil
        default:          return actions.isEmpty ? nil : .updated
        }
    }

    private static func resource(from entry: [String: Any?], action: TfAction,
                                 idSuffix: String = "") -> TfResource {
        let change = entry["change"] as? [String: Any?] ?? [:]
        let address = (entry["address"] as? String ?? "?") + idSuffix
        return TfResource(
            id: address,
            address: address,
            action: action,
            typeName: entry["type"] as? String,
            name: entry["name"] as? String,
            before: JSONValue.from(unwrap(change["before"])),
            after: JSONValue.from(unwrap(change["after"])),
            beforeSensitive: JSONValue.from(unwrap(change["before_sensitive"])),
            afterSensitive: JSONValue.from(unwrap(change["after_sensitive"])),
            afterUnknown: JSONValue.from(unwrap(change["after_unknown"])),
            replaceReasons: (change["replace_paths"] as? [[Any?]] ?? []).map(humanReplacePath),
            actionReason: (entry["action_reason"] as? String).flatMap(replaceReasonText)
        )
    }

    /// A replace_paths entry like ["tags","env"] → tags.env and
    /// ["triggers",0,"value"] → triggers[0].value.
    private static func humanReplacePath(_ steps: [Any?]) -> String {
        var out = ""
        for step in steps {
            if let s = step as? String {
                out += out.isEmpty ? s : "." + s
            } else if let n = step as? NSNumber {
                out += "[\(n.intValue)]"
            }
        }
        return out
    }

    /// Only the replacement-relevant action reasons are surfaced; other
    /// reasons are ordinary update details the diff already shows.
    private static func replaceReasonText(_ raw: String) -> String? {
        switch raw {
        case "replace_because_cannot_update": return "cannot be updated in place"
        case "replace_because_tainted":       return "the resource is tainted"
        case "replace_by_request":            return "replacement was requested"
        case "replace_by_triggers":           return "a replace trigger changed"
        default:                              return nil
        }
    }

    /// Flatten a `[String: Any?]` subscript (Any??) for JSONValue.from.
    private static func unwrap(_ v: Any??) -> Any? { v ?? nil }
}
