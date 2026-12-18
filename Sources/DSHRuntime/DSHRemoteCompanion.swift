import Foundation
import Security

public enum DSHRemoteRunner: String, Codable, Sendable {
    case dsh
    case codex
    case claudeCode = "claude-code"
}

public enum DSHRemoteCompanionError: Error, LocalizedError, Sendable {
    case invalidOrigin
    case invalidPairing
    case expired
    case invalidTrustAnchor
    case frameTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidOrigin: return "Use the HTTPS origin of the configured DSH companion."
        case .invalidPairing: return "The DSH companion pairing is invalid."
        case .expired: return "The DSH companion pairing has expired."
        case .invalidTrustAnchor: return "The DSH companion trust certificate is invalid."
        case .frameTooLarge: return "The DSH companion sent a frame above the size limit."
        }
    }
}

/// Decode the one-time pairing document created on the explicitly selected companion.
public struct DSHRemotePairingOffer: Decodable, Sendable, CustomStringConvertible {
    public let endpoint: URL
    public let runner: DSHRemoteRunner
    public var expiresAt: Date { Date(timeIntervalSince1970: Double(expiration) / 1000) }
    public var description: String { "DSH remote pairing offer (credential protected)" }
    fileprivate let code: String
    private let expiration: Int64

    private enum CodingKeys: String, CodingKey {
        case endpoint, runner, code
        case expiration = "expiresAt"
    }
}

/// The paired device's scoped credential. Store its encoded representation in the host's Keychain.
public struct DSHRemotePairing: Codable, Sendable, CustomStringConvertible {
    public let endpoint: URL
    public let runner: DSHRemoteRunner
    public let workspace: String
    public var expiresAt: Date { Date(timeIntervalSince1970: Double(expiration) / 1000) }
    public var description: String { "DSH remote pairing (credential protected)" }
    fileprivate let token: String
    private let expiration: Int64

    fileprivate init(endpoint: URL, runner: DSHRemoteRunner, workspace: String, expiration: Int64, token: String) {
        self.endpoint = endpoint
        self.runner = runner
        self.workspace = workspace
        self.expiration = expiration
        self.token = token
    }
}

/// An explicitly paired account-independent HTTPS companion using ACP v1.
public final class DSHRemoteCompanion: Sendable {
    public let pairing: DSHRemotePairing
    private let session: URLSession
    private static let frameLimit = 2 * 1024 * 1024

    /// Use the system trust store by default. A private service can use a DER root
    /// certificate the host obtained and verified separately from the network.
    public init(pairing: DSHRemotePairing, trustAnchor: Data? = nil) throws {
        try Self.validateOrigin(pairing.endpoint)
        guard Self.validSecret(pairing.token), !pairing.workspace.isEmpty, pairing.workspace.utf8.count <= 4096 else {
            throw DSHRemoteCompanionError.invalidPairing
        }
        guard pairing.expiresAt > Date() else { throw DSHRemoteCompanionError.expired }
        self.pairing = pairing
        self.session = try Self.makeSession(pairing.endpoint, trustAnchor: trustAnchor)
    }

    deinit { session.invalidateAndCancel() }

    /// Exchange a single-use offer for a bearer scoped to this companion's runner and workspace.
    public static func pair(_ offer: DSHRemotePairingOffer, trustAnchor: Data? = nil) async throws -> DSHRemoteCompanion {
        try validateOrigin(offer.endpoint)
        guard validSecret(offer.code) else { throw DSHRemoteCompanionError.invalidPairing }
        guard offer.expiresAt > Date() else { throw DSHRemoteCompanionError.expired }
        let session = try makeSession(offer.endpoint, trustAnchor: trustAnchor)
        defer { session.invalidateAndCancel() }
        let request = request(offer.endpoint, "pair", method: "POST", token: offer.code)
        let (bytes, response) = try await session.bytes(for: request)
        try check(response, status: 201, mimeType: "application/json")
        var data = Data()
        for try await byte in bytes {
            guard data.count < 8192 else { throw DSHRemoteCompanionError.invalidPairing }
            data.append(byte)
        }
        let grant = try JSONDecoder().decode(Grant.self, from: data)
        guard grant.protocolVersion == 1, grant.runner == offer.runner else {
            throw DSHRemoteCompanionError.invalidPairing
        }
        return try DSHRemoteCompanion(pairing: DSHRemotePairing(
            endpoint: offer.endpoint, runner: grant.runner, workspace: grant.workspace,
            expiration: grant.expiresAt, token: grant.token
        ), trustAnchor: trustAnchor)
    }

    /// Open the remote ACP link. Hosts own request IDs, UI approval, and session resume.
    public func openACP() async throws -> DSHACPConnection {
        guard pairing.expiresAt > Date() else { throw DSHRemoteCompanionError.expired }
        var output = Self.request(pairing.endpoint, "acp/output", method: "GET", token: pairing.token)
        output.setValue("application/x-ndjson", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: output)
        let accepted = try Self.check(response, status: 200, mimeType: "application/x-ndjson")
        guard let connectionID = accepted.value(forHTTPHeaderField: "DSH-ACP-Connection"),
              UUID(uuidString: connectionID) != nil else { throw DSHTransportError.unexpectedResponse }

        let (frames, continuation) = AsyncThrowingStream<DSHValue, Error>.makeStream(bufferingPolicy: .bufferingOldest(512))
        let reader = Task {
            do {
                let decoder = JSONDecoder()
                var line = Data()
                for try await byte in bytes {
                    if byte != 10 {
                        guard line.count < Self.frameLimit else { throw DSHRemoteCompanionError.frameTooLarge }
                        line.append(byte)
                        continue
                    }
                    if line.isEmpty { continue }
                    let frame = try decoder.decode(DSHValue.self, from: line)
                    guard frame["jsonrpc"]?.string == "2.0" else { throw DSHTransportError.unexpectedResponse }
                    line.removeAll(keepingCapacity: true)
                    switch continuation.yield(frame) {
                    case .dropped: throw DSHTransportError.eventsLost
                    case .terminated: return
                    default: break
                    }
                }
                guard line.isEmpty else { throw DSHTransportError.unexpectedResponse }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in reader.cancel() }
        return DSHACPConnection(frames: frames, reader: reader) { frame in
            guard self.pairing.expiresAt > Date() else { throw DSHRemoteCompanionError.expired }
            var input = Self.request(self.pairing.endpoint, "acp/input", method: "POST", token: self.pairing.token)
            input.setValue(connectionID, forHTTPHeaderField: "DSH-ACP-Connection")
            input.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body = try JSONEncoder().encode(frame)
            guard body.count <= Self.frameLimit else { throw DSHRemoteCompanionError.frameTooLarge }
            input.httpBody = body
            let (_, response) = try await self.session.bytes(for: input)
            try Self.check(response, status: 204)
        }
    }

    /// Wait up to two seconds to replace a closed link. The host then handshakes and resumes its known session.
    public func reconnectACP() async throws -> DSHACPConnection {
        do {
            return try await withThrowingTaskGroup(of: DSHACPConnection.self) { group in
                group.addTask {
                    while true {
                        try Task.checkCancellation()
                        do {
                            let connection = try await self.openACP()
                            if Task.isCancelled {
                                connection.close()
                                throw CancellationError()
                            }
                            return connection
                        } catch DSHTransportError.httpStatus(409) {
                            try await Task.sleep(nanoseconds: 100_000_000)
                        }
                    }
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    throw URLError(.timedOut)
                }
                defer { group.cancelAll() }
                guard let connection = try await group.next() else { throw CancellationError() }
                try Task.checkCancellation()
                return connection
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// Revoke this pairing on the computer and cancel the client's open streams.
    public func revoke() async throws {
        let request = Self.request(pairing.endpoint, "pair", method: "DELETE", token: pairing.token)
        let (_, response) = try await session.bytes(for: request)
        try Self.check(response, status: 204)
        session.invalidateAndCancel()
    }

    private static func validateOrigin(_ url: URL) throws {
        guard let origin = URLComponents(url: url, resolvingAgainstBaseURL: false), origin.scheme == "https",
              let host = origin.host, !host.isEmpty, origin.user == nil, origin.password == nil,
              origin.query == nil, origin.fragment == nil, origin.path.isEmpty || origin.path == "/",
              (1...65535).contains(origin.port ?? 443) else {
            throw DSHRemoteCompanionError.invalidOrigin
        }
    }

    private static func validSecret(_ secret: String) -> Bool {
        let bytes = secret.utf8
        return bytes.count == 43 && bytes.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    private static func makeSession(_ endpoint: URL, trustAnchor: Data?) throws -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        return URLSession(configuration: configuration, delegate: try RemoteTLSDelegate(
            host: endpoint.host ?? "", trustAnchor: trustAnchor
        ), delegateQueue: nil)
    }

    private static func request(_ origin: URL, _ path: String, method: String, token: String) -> URLRequest {
        let url = ("v1/companion/" + path).split(separator: "/").reduce(origin) {
            $0.appendingPathComponent(String($1))
        }
        var request = URLRequest(url: url, timeoutInterval: 45)
        request.httpMethod = method
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    @discardableResult
    private static func check(_ response: URLResponse, status: Int, mimeType: String? = nil) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw DSHTransportError.unexpectedResponse }
        guard http.statusCode == status else { throw DSHTransportError.httpStatus(http.statusCode) }
        guard mimeType == nil || http.mimeType == mimeType else { throw DSHTransportError.unexpectedResponse }
        return http
    }

    private struct Grant: Decodable {
        let protocolVersion: Int
        let runner: DSHRemoteRunner
        let workspace: String
        let expiresAt: Int64
        let token: String
    }
}

private final class RemoteTLSDelegate: NSObject, URLSessionTaskDelegate {
    private let host: String
    private let trustAnchor: SecCertificate?

    init(host: String, trustAnchor: Data?) throws {
        self.host = host.lowercased()
        if let trustAnchor {
            guard let certificate = SecCertificateCreateWithData(nil, trustAnchor as CFData) else {
                throw DSHRemoteCompanionError.invalidTrustAnchor
            }
            self.trustAnchor = certificate
        } else {
            self.trustAnchor = nil
        }
    }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              challenge.protectionSpace.host.lowercased() == host else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        guard let trustAnchor else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let trust = challenge.protectionSpace.serverTrust,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [trustAnchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
