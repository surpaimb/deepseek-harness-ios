import Foundation

public struct DSHSessionPreset: Decodable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let description: String
    public let order: Int
    public let isDefault: Bool
}

public struct DSHSessionPresetState: Decodable, Sendable, Equatable {
    public let presetId: String
    public let selectable: Bool
}

public extension DSHClient {
    /// Lists the built-in compositions the embedded SDK can select for a new session.
    func availableSessionPresets() async throws -> [DSHSessionPreset] {
        let result = try await call("runtime/presets/list")
        guard let presets = result["presets"], presets.array != nil else { throw DSHTransportError.unexpectedResponse }
        return try JSONDecoder().decode([DSHSessionPreset].self, from: JSONEncoder().encode(presets))
    }

    func sessionPreset(sessionID: String) async throws -> DSHSessionPresetState {
        let result = try await call("session/preset/get", params: ["sessionId": .string(sessionID)])
        return try JSONDecoder().decode(DSHSessionPresetState.self, from: JSONEncoder().encode(result))
    }

    /// Selects a built-in composition for an idle root session before its first turn.
    @discardableResult
    func selectSessionPreset(_ presetID: String, sessionID: String) async throws -> DSHSessionPresetState {
        let result = try await call("session/preset/select", params: ["sessionId": .string(sessionID), "presetId": .string(presetID)])
        return try JSONDecoder().decode(DSHSessionPresetState.self, from: JSONEncoder().encode(result))
    }
}
