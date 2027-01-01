import Foundation

public enum JSON: Codable, Equatable, Sendable {
    case object([String: JSON]), array([JSON]), string(String), integer(Int), decimal(Double), bool(Bool), null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .integer(value) }
        else if let value = try? container.decode(Double.self) { self = .decimal(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSON].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSON].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .decimal(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    public subscript(_ key: String) -> JSON { object?[key] ?? .null }
    public var object: [String: JSON]? { if case .object(let result) = self { return result }; return nil }
    public var array: [JSON]? { if case .array(let result) = self { return result }; return nil }
    public var string: String? { if case .string(let result) = self { return result }; return nil }
    public var integer: Int? { if case .integer(let result) = self { return result }; return nil }
    public var bool: Bool? { if case .bool(let result) = self { return result }; return nil }

    public var display: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let encoded = try? encoder.encode(self)
        return encoded.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }
}

extension JSON: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .integer(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSON...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSON)...) { self = .object(Dictionary(uniqueKeysWithValues: elements)) }
}

public enum ClientError: LocalizedError {
    case connection(String)
    case timeout(String)
    case remote(Int, String)
    case invalid(String)

    public var errorDescription: String? {
        switch self {
        case .connection(let message), .invalid(let message): return message
        case .timeout(let method): return "请求超时（\(method)）"
        case .remote(_, let message): return message
        }
    }

    public var deliveryUncertain: Bool {
        switch self {
        case .connection, .timeout: return true
        case .remote, .invalid: return false
        }
    }
}
