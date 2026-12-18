import Foundation

public enum DSHValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int)
    case number(Double)
    case string(String)
    case array([DSHValue])
    case object([String: DSHValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .integer(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([DSHValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: DSHValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    public var string: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    public var array: [DSHValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    public var integer: Int? {
        guard case .integer(let value) = self else { return nil }
        return value
    }

    public var object: [String: DSHValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    public subscript(_ key: String) -> DSHValue? {
        object?[key]
    }
}

public struct DSHMessage: Decodable, Sendable {
    public let id: DSHValue?
    public let method: String
    public let params: DSHValue?

    public var sessionID: String? { params?["sessionId"]?.string }
}

public struct DSHRPCError: Decodable, Error, LocalizedError, Sendable {
    public let code: DSHValue
    public let message: String

    public var errorDescription: String? { message }
}

public enum DSHTransportError: Error, LocalizedError, Sendable {
    case invalidEndpoint
    case unexpectedResponse
    case httpStatus(Int)
    case eventsLost

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "DSH reported an invalid loopback endpoint."
        case .unexpectedResponse: return "DSH returned an unexpected response."
        case .httpStatus(let status): return "DSH returned HTTP \(status)."
        case .eventsLost: return "DSH events fell behind. Reconnect and resume the session."
        }
    }
}
