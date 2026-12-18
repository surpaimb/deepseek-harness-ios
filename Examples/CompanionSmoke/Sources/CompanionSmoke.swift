import DSHRuntime
import Foundation

private struct SmokeError: LocalizedError {
    let errorDescription: String?

    init(_ description: String) {
        errorDescription = description
    }
}

private struct HeldApproval: Error {
    let request: DSHValue
}

private struct ACP {
    private let connection: DSHACPConnection
    private var frames: AsyncThrowingStream<DSHValue, Error>.Iterator
    private var nextID = 0
    private(set) var streamed = ""

    init(_ connection: DSHACPConnection) {
        self.connection = connection
        frames = connection.frames.makeAsyncIterator()
    }

    func close() { connection.close() }

    mutating func request(
        _ method: String, _ params: [String: DSHValue],
        permission: @Sendable (DSHValue, DSHACPConnection) async throws -> Void = { _, _ in
            throw SmokeError("Received an unexpected approval request.")
        }
    ) async throws -> DSHValue {
        nextID += 1
        let id = DSHValue.integer(nextID)
        try await connection.send(.object([
            "jsonrpc": .string("2.0"), "id": id, "method": .string(method), "params": .object(params),
        ]))
        streamed = ""
        while let frame = try await frames.next() {
            switch frame["method"]?.string {
            case "session/update":
                if let text = frame["params"]?["update"]?["content"]?["text"]?.string { streamed += text }
            case "session/request_permission":
                try await permission(frame, connection)
            default:
                if frame["id"] == id {
                    guard let result = frame["result"] else { throw SmokeError("ACP request failed.") }
                    return result
                }
            }
        }
        throw SmokeError("ACP stream closed before the reply.")
    }

    mutating func handshake() async throws {
        let reply = try await request("initialize", ["protocolVersion": .integer(1)])
        guard reply["protocolVersion"] == .integer(1) else { throw SmokeError("Incorrect ACP version.") }
    }
}

@main
struct CompanionSmoke {
    static func main() async throws {
        guard CommandLine.arguments.count == 3 else { throw SmokeError("Expected an offer and a DER trust root.") }
        let offer = try JSONDecoder().decode(DSHRemotePairingOffer.self, from: Data(contentsOf:
            URL(fileURLWithPath: CommandLine.arguments[1])
        ))
        let root = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        do {
            _ = try await DSHRemoteCompanion.pair(offer)
            throw SmokeError("An untrusted companion was accepted.")
        } catch is URLError {
            // The next attempt accepts the explicitly configured root.
        }
        let companion = try await DSHRemoteCompanion.pair(offer, trustAnchor: root)
        let saved = try JSONEncoder().encode(companion.pairing)
        let pairing = try JSONDecoder().decode(DSHRemotePairing.self, from: saved)
        let original = try await companion.openACP()
        var first = ACP(original)
        try await first.handshake()
        let workspace = ["cwd": DSHValue.string(pairing.workspace), "mcpServers": .array([])]
        let result = try await first.request("session/new", workspace)
        guard let session = result["sessionId"] else { throw SmokeError("No ACP session was created.") }
        let restored = try DSHRemoteCompanion(pairing: pairing, trustAnchor: root)
        let pending: DSHValue
        do {
            _ = try await first.request("session/prompt", prompt(session, "Read welcome.txt")) { frame, _ in
                throw HeldApproval(request: frame)
            }
            throw SmokeError("The tool ran without asking for permission.")
        } catch let held as HeldApproval {
            pending = held.request
        }
        guard !first.streamed.contains("dsh-simulator-marker-") else {
            throw SmokeError("The tool result streamed before the choice.")
        }
        let cancelledReconnect = Task { try await restored.reconnectACP() }
        try await Task.sleep(for: .milliseconds(250))
        cancelledReconnect.cancel()
        do {
            try await cancelledReconnect.value.close()
            throw SmokeError("The cancelled reconnect kept a wire open.")
        } catch is CancellationError {}
        do {
            try await restored.reconnectACP().close()
            throw SmokeError("Reconnect replaced an active wire.")
        } catch let error as URLError where error.code == .timedOut {}

        let replacing = Task { try await restored.reconnectACP() }
        try await Task.sleep(for: .milliseconds(250))
        first.close()
        var second = ACP(try await replacing.value)
        try await second.handshake()
        _ = try await second.request("session/resume", workspace.merging(["sessionId": session]) { _, new in new })
        do {
            try await original.send(approvalResponse(pending))
            throw SmokeError("An approval from the disconnected wire was accepted.")
        } catch DSHTransportError.httpStatus(409) {}

        // The reconnect window is for obtaining the stream, including when the stream later idles.
        try await Task.sleep(for: .milliseconds(2150))
        let unapproved = try await second.request("session/prompt", prompt(session, "Verify saved simulator smoke context"))
        guard unapproved["stopReason"] == .string("end_turn"), second.streamed.contains("The previous tool result is missing.") else {
            throw SmokeError("The interrupted approval unexpectedly ran the tool.")
        }
        let approved = try await second.request("session/prompt", prompt(session, "Read welcome.txt")) { frame, connection in
            try await connection.send(approvalResponse(frame))
        }
        guard approved["stopReason"] == .string("end_turn"), second.streamed.contains("dsh-simulator-marker-") else {
            throw SmokeError("The freshly approved tool result did not stream.")
        }
        let resumed = try await second.request("session/prompt", prompt(session, "Verify saved simulator smoke context"))
        guard resumed["stopReason"] == .string("end_turn"), second.streamed.contains("Restored:") else {
            throw SmokeError("The existing session did not resume.")
        }
        try await restored.revoke()
        second.close()
        do {
            let revoked = try DSHRemoteCompanion(pairing: pairing, trustAnchor: root)
            try await revoked.reconnectACP().close()
            throw SmokeError("Reconnect opened a wire with a revoked pairing.")
        } catch DSHTransportError.httpStatus(401) {}
        print("Swift companion smoke passed. Pending approval disconnect, stale reply, reconnect deadline, cancellation and revocation were checked.")
    }

    private static func prompt(_ id: DSHValue, _ text: String) -> [String: DSHValue] {
        ["sessionId": id, "prompt": .array([.object(["type": .string("text"), "text": .string(text)])])]
    }

    private static func approvalResponse(_ frame: DSHValue) throws -> DSHValue {
        guard let id = frame["id"], let option = frame["params"]?["options"]?.array?.first(where: {
            $0["kind"]?.string == "allow_once"
        })?["optionId"] else { throw SmokeError("The permission request omitted allow-once.") }
        return .object([
            "jsonrpc": .string("2.0"), "id": id,
            "result": .object(["outcome": .object(["outcome": .string("selected"), "optionId": option])]),
        ])
    }
}
