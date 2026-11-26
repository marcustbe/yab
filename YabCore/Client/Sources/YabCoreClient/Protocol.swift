import Foundation

/// Only JSON values cross the process boundary. Undefined script results become null.
public enum JSONValue: Codable, Sendable, Equatable {
    case null, bool(Bool), number(Double), string(String)
    case array([JSONValue]), object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    public var string: String? { if case .string(let v) = self { return v }; return nil }
    public var number: Double? { if case .number(let v) = self { return v }; return nil }
    public var object: [String: JSONValue]? { if case .object(let v) = self { return v }; return nil }
    public subscript(_ key: String) -> JSONValue { object?[key] ?? .null }
}
public struct YabCoreEvent: Sendable, Equatable {
    public let name: String
    public let params: [String: JSONValue]
    public init(name: String, params: [String: JSONValue]) { self.name = name; self.params = params }
    public var tab: String? { params["tab"]?.string }
}
public enum YabCoreError: Error, LocalizedError, Sendable, CustomStringConvertible {
    case disconnected, timeout, protocolViolation(String), remote(String), transport(String)
    public var errorDescription: String? { description }
    public var description: String {
        switch self {
        case .disconnected: return "YabCore disconnected"
        case .timeout: return "YabCore request timed out"
        case .protocolViolation(let s), .remote(let s), .transport(let s): return s
        }
    }
}
struct Request: Encodable {
    let v = 1
    let id: String
    let method: String
    let params: [String: JSONValue]
    /// How long this request may take, said to the helper too: without it
    /// the helper answers "Operation timed out" at 20 s from its arrival.
    var timeout: Double? = nil
}
struct Envelope: Decodable {
    let v: Int
    let id: String?
    let event: String?
    let params: [String: JSONValue]?
    let result: JSONValue?
    let error: JSONValue?
}
extension Envelope {
    /// The same envelope JSONDecoder reads, through JSONSerialization: decoding
    /// JSONValue with Codable throws and discards an error for every type it
    /// tries first (four per object, three per string), on every message.
    init(wire data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = root["v"] as? NSNumber, !version.isBoolean,
              let v = Int(exactly: version.doubleValue) else {
            throw YabCoreError.protocolViolation("Malformed message")
        }
        func text(_ key: String) throws -> String? {
            switch root[key] {
            case nil, is NSNull: return nil
            case let value as String: return value
            default: throw YabCoreError.protocolViolation("Malformed message")
            }
        }
        func value(_ key: String) throws -> JSONValue? {
            guard let raw = root[key], !(raw is NSNull) else { return nil }
            guard let value = JSONValue(foundation: raw) else { throw YabCoreError.protocolViolation("Malformed message") }
            return value
        }
        self.v = v
        id = try text("id")
        event = try text("event")
        switch try value("params") {
        case nil: params = nil
        case .object(let object)?: params = object
        default: throw YabCoreError.protocolViolation("Malformed message")
        }
        result = try value("result")
        error = try value("error")
    }
}
private extension NSNumber {
    var isBoolean: Bool { CFGetTypeID(self) == CFBooleanGetTypeID() }
}
public extension JSONValue {
    /// A value JSONSerialization made (or any Foundation JSON object), with no
    /// Codable round trip. Nil for anything JSON can't hold.
    init?(foundation value: Any) {
        switch value {
        case is NSNull: self = .null
        case let string as String: self = .string(string)
        case let number as NSNumber:
            if number.isBoolean { self = .bool(number.boolValue) }
            else { let double = number.doubleValue; guard double.isFinite else { return nil }; self = .number(double) }
        case let array as [Any]:
            var values: [JSONValue] = []
            values.reserveCapacity(array.count)
            for item in array { guard let value = JSONValue(foundation: item) else { return nil }; values.append(value) }
            self = .array(values)
        case let object as [String: Any]:
            var values: [String: JSONValue] = [:]
            values.reserveCapacity(object.count)
            for (key, item) in object { guard let value = JSONValue(foundation: item) else { return nil }; values[key] = value }
            self = .object(values)
        default: return nil
        }
    }
    /// The value as JSONSerialization would have read it (numbers and
    /// booleans as NSNumber, so `as? Int` and `as? Bool` still work).
    var foundation: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return NSNumber(value: value)
        case .number(let value): return NSNumber(value: value)
        case .string(let value): return value
        case .array(let values): return values.map(\.foundation)
        case .object(let values): return values.mapValues(\.foundation)
        }
    }
}
