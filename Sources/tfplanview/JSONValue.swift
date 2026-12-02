import Foundation

/// A minimal ordered JSON value model. Object keys are kept sorted so that the
/// old and new renderings of a resource always walk attributes in the same
/// order (which keeps the side-by-side alignment stable).
indirect enum JSONValue {
    case null
    case bool(Bool)
    case number(NSNumber)
    case string(String)
    case array([JSONValue])
    case object([(key: String, value: JSONValue)])

    var isNull: Bool { if case .null = self { return true }; return false }
    var isTrue: Bool { if case .bool(let b) = self { return b }; return false }
    var isFalse: Bool { if case .bool(let b) = self { return !b }; return false }

    var objectPairs: [(key: String, value: JSONValue)]? {
        if case .object(let p) = self { return p }
        return nil
    }
    var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }
    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    /// Look up a key (objects) or fall back to nothing. Null behaves like an empty object.
    func member(_ key: String) -> JSONValue? {
        if isNull { return .null }
        return objectPairs?.first(where: { $0.key == key })?.value
    }
    func element(_ i: Int) -> JSONValue? {
        if isNull { return .null }
        guard let a = arrayValue, i < a.count else { return .null }
        return a[i]
    }

    /// True when both sides of a comparison are "container-like" (object/array/null).
    var isContainerish: Bool {
        switch self {
        case .object, .array, .null: return true
        default: return false
        }
    }

    // MARK: - Conversion from JSONSerialization output

    static func from(_ any: Any?) -> JSONValue {
        switch any {
        case .none, is NSNull:
            return .null
        case let n as NSNumber where CFGetTypeID(n) == CFBooleanGetTypeID():
            return .bool(n.boolValue)
        case let n as NSNumber:
            return .number(n)
        case let s as String:
            return .string(s)
        case let arr as [Any?]:
            return .array(arr.map(JSONValue.from))
        case let dict as [String: Any?]:
            let pairs = dict.map { (key: $0.key, value: JSONValue.from($0.value)) }
                            .sorted { $0.key < $1.key }
            return .object(pairs)
        default:
            return .null
        }
    }
}
