import Foundation

/// A value that was either read successfully or could not be read.
///
/// Encodes as the plain value on success, or as `{"value": null, "reason": "..."}`
/// when unavailable, so missing data is always visible in the JSON as `null`
/// together with a short explanation.
nonisolated enum Reading<T: Codable & Sendable>: Codable, Sendable {
    case value(T)
    case unavailable(String)

    var value: T? {
        if case .value(let v) = self { return v }
        return nil
    }

    init(_ optional: T?, reason: @autoclosure () -> String) {
        if let optional {
            self = .value(optional)
        } else {
            self = .unavailable(reason())
        }
    }

    private enum UnavailableKeys: String, CodingKey {
        case value
        case reason
    }

    init(from decoder: any Decoder) throws {
        if let keyed = try? decoder.container(keyedBy: UnavailableKeys.self),
           keyed.allKeys.count == 2,
           try keyed.decodeNil(forKey: .value),
           let reason = try? keyed.decode(String.self, forKey: .reason) {
            self = .unavailable(reason)
            return
        }
        let container = try decoder.singleValueContainer()
        self = .value(try container.decode(T.self))
    }

    func encode(to encoder: any Encoder) throws {
        switch self {
        case .value(let v):
            var container = encoder.singleValueContainer()
            try container.encode(v)
        case .unavailable(let reason):
            var container = encoder.container(keyedBy: UnavailableKeys.self)
            try container.encodeNil(forKey: .value)
            try container.encode(reason, forKey: .reason)
        }
    }
}

nonisolated extension Reading: Equatable where T: Equatable {}

/// Loosely typed JSON value, used to dump IORegistry and plist dictionaries as-is.
nonisolated enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    /// Converts a Foundation / CoreFoundation property-list value.
    /// `Data` becomes a hex string in angle brackets (`<00ff…>`), like `ioreg` prints it.
    static func from(_ any: Any) -> JSONValue {
        let object = any as AnyObject
        if CFGetTypeID(object) == CFBooleanGetTypeID() {
            return .bool((object as? NSNumber)?.boolValue ?? false)
        }
        switch any {
        case let number as NSNumber:
            if CFNumberIsFloatType(number) {
                return .double(number.doubleValue)
            }
            return .int(number.int64Value)
        case let string as String:
            return .string(string)
        case let data as Data:
            return .string("<" + Hex.string(data) + ">")
        case let date as Date:
            return .string(date.ISO8601Format())
        case let array as [Any]:
            return .array(array.map(JSONValue.from))
        case let dict as [String: Any]:
            return .object(dict.mapValues(JSONValue.from))
        default:
            return .string(String(describing: any))
        }
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

nonisolated enum Hex {
    static func string<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        let digits = Array("0123456789abcdef".utf8)
        var out = [UInt8]()
        out.reserveCapacity(bytes.underestimatedCount * 2)
        for b in bytes {
            out.append(digits[Int(b >> 4)])
            out.append(digits[Int(b & 0x0F)])
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func format(_ value: some BinaryInteger, width: Int = 4) -> String {
        let s = String(value, radix: 16, uppercase: true)
        return "0x" + String(repeating: "0", count: max(0, width - s.count)) + s
    }
}

nonisolated struct RectInfo: Codable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double

    init(_ rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        width = rect.size.width
        height = rect.size.height
    }
}
