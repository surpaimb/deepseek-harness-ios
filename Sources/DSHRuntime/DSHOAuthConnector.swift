import CryptoKit
import Foundation
import Security

/// Owns OAuth state for a single host account and connector. Retain one instance for the account session.
public actor DSHOAuthConnector {
    public nonisolated let configuration: DSHOAuthConfiguration

    private struct Pending {
        let id: UUID
        let state: String
        let verifier: String
        let expiresAt: Date
        let uptimeDeadline: TimeInterval
    }

    private struct Token: Codable {
        let access: String
        let refresh: String?
        let expiresAt: Date?
        let scopes: [String]

        var grant: DSHOAuthGrant {
            DSHOAuthGrant(expiresAt: expiresAt, scopes: scopes, canRefresh: refresh != nil)
        }
    }

    private struct Record: Codable {
        let token: Token
        let revoking: Bool
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let token_type: String
        let expires_in: Int?
        let scope: String?
    }

    struct Storage: Sendable {
        let load: @Sendable () throws -> Data?
        let save: @Sendable (Data) throws -> Void
        let remove: @Sendable () throws -> Void
    }

    typealias Transport = @Sendable (URLRequest, Bool) async throws -> Data

    private let storage: Storage
    private let transport: Transport
    private let scopeKey: String
    private var pending: Pending?

    /// The host account is a stable opaque identifier within the host's Keychain access group.
    public init(configuration: DSHOAuthConfiguration, hostBundleID: String, accountID: String) throws {
        guard DSHOAuthConfiguration.identifier(hostBundleID), DSHOAuthConfiguration.identifier(accountID) else {
            throw DSHOAuthError.invalidConfiguration
        }
        let identity = try JSONEncoder().encode([
            accountID, configuration.id, configuration.issuer.absoluteString, configuration.clientID,
            configuration.redirectURI.absoluteString, configuration.authorizationEndpoint.absoluteString,
            configuration.tokenEndpoint.absoluteString, configuration.revocationEndpoint?.absoluteString ?? "",
            configuration.resource?.absoluteString ?? "", String(configuration.requiresIssuerInCallback)
        ] + configuration.scopes)
        let entry = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        let keychain = DSHCredentials(service: hostBundleID + ".dsh-connectors")
        let transport = DSHOAuthHTTPTransport()
        self.init(configuration: configuration, storage: Storage(
            load: {
                guard let value = try keychain.get(account: entry) else { return nil }
                guard let decoded = Data(base64Encoded: value) else { throw DSHOAuthError.invalidTokenResponse }
                return decoded
            },
            save: { try keychain.set($0.base64EncodedString(), account: entry) },
            remove: { try keychain.remove(account: entry) }
        ), scopeKey: keychain.service + ":" + entry,
        transport: { request, expectsJSON in try await transport.send(request, expectsJSON: expectsJSON) })
    }

    init(configuration: DSHOAuthConfiguration, storage: Storage, scopeKey: String = UUID().uuidString,
         transport: @escaping Transport) {
        self.configuration = configuration
        self.storage = storage
        self.scopeKey = scopeKey
        self.transport = transport
    }

    public func beginAuthorization() throws -> DSHOAuthAuthorization {
        guard !DSHOAuthMutationGate.shared.isHeld(scopeKey) else { throw DSHOAuthError.operationInProgress }
        if let pending, isCurrent(pending) { throw DSHOAuthError.authorizationInProgress }
        // Detach the previous grant deliberately before authorizing a new account on this connector.
        guard try storage.load() == nil else { throw DSHOAuthError.existingGrant }

        let state = try Self.randomURLSafe()
        let verifier = try Self.randomURLSafe()
        let challenge = Self.base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let lifetime: TimeInterval = 600
        let now = Date()
        let authorization = Pending(id: UUID(), state: state, verifier: verifier,
                                    expiresAt: now.addingTimeInterval(lifetime),
                                    uptimeDeadline: ProcessInfo.processInfo.systemUptime + lifetime)
        var url = URLComponents(url: configuration.authorizationEndpoint, resolvingAgainstBaseURL: true)
        var parameters = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: configuration.redirectURI.absoluteString),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        if !configuration.scopes.isEmpty { parameters.append(URLQueryItem(name: "scope", value: configuration.scopes.joined(separator: " "))) }
        if let resource = configuration.resource { parameters.append(URLQueryItem(name: "resource", value: resource.absoluteString)) }
        let query = (url?.queryItems ?? []) + parameters
        url?.queryItems = query
        // OAuth uses form semantics for authorization query values.
        let encodedQuery = url?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        url?.percentEncodedQuery = encodedQuery
        guard let address = url?.url else { throw DSHOAuthError.invalidConfiguration }
        pending = authorization
        return DSHOAuthAuthorization(id: authorization.id, url: address, expiresAt: authorization.expiresAt)
    }

    public func cancelAuthorization(_ id: UUID) {
        if pending?.id == id { pending = nil }
    }

    @discardableResult
    public func completeAuthorization(_ id: UUID, callback: URL) async throws -> DSHOAuthGrant {
        try DSHOAuthMutationGate.shared.acquire(scopeKey)
        defer { DSHOAuthMutationGate.shared.release(scopeKey) }
        guard let request = pending, request.id == id, isCurrent(request) else { throw DSHOAuthError.authorizationExpired }
        let parameters = try validateCallback(callback, for: request)
        // A valid callback is single-use, including denial and network failure.
        pending = nil
        if parameters["error"] != nil { throw DSHOAuthError.authorizationDenied }
        guard let code = parameters["code"], Self.validSecret(code) else { throw DSHOAuthError.invalidCallback }

        guard try storage.load() == nil else { throw DSHOAuthError.existingGrant }
        let token = try await requestToken(fields: [
            ("grant_type", "authorization_code"), ("code", code), ("code_verifier", request.verifier),
            ("redirect_uri", configuration.redirectURI.absoluteString)
        ])
        try save(token, revoking: false)
        return token.grant
    }

    /// Shows stored grant metadata. Expired grants remain visible until disconnected.
    public func grant() throws -> DSHOAuthGrant? {
        guard let record = try record(), !record.revoking else { return nil }
        return record.token.grant
    }

    /// Refreshes explicitly. Use after a server responds with an expired or invalid access token.
    @discardableResult
    public func refresh() async throws -> DSHOAuthGrant {
        try DSHOAuthMutationGate.shared.acquire(scopeKey)
        defer { DSHOAuthMutationGate.shared.release(scopeKey) }
        guard let record = try record(), !record.revoking else { throw DSHOAuthError.disconnected }
        guard let refresh = record.token.refresh else { throw DSHOAuthError.refreshUnavailable }
        let token = try await requestToken(fields: [
            ("grant_type", "refresh_token"), ("refresh_token", refresh)
        ], previous: record.token)
        // Save rotated credentials even if cancellation arrived after the server returned successfully.
        try save(token, revoking: false)
        return token.grant
    }

    /// Attaches this connector's bearer to its exact declared resource.
    /// A host may use the result for an approved outbound API request with redirects disabled.
    public func authorizationHeader(for resource: URL) async throws -> String {
        guard resource == configuration.resource else { throw DSHOAuthError.invalidConfiguration }
        guard !DSHOAuthMutationGate.shared.isHeld(scopeKey) else { throw DSHOAuthError.operationInProgress }
        guard let record = try record(), !record.revoking else { throw DSHOAuthError.disconnected }
        if let expiry = record.token.expiresAt, expiry <= Date() {
            try await refresh()
            guard let renewed = try self.record(), !renewed.revoking,
                  renewed.token.expiresAt.map({ $0 > Date() }) ?? true else { throw DSHOAuthError.disconnected }
            return "Bearer " + renewed.token.access
        }
        return "Bearer " + record.token.access
    }

    /// Returns a host-created entry for the standard ACP mcpServers array.
    public func acpMCPServer(named name: String) async throws -> DSHValue {
        try await acpMCPServer(named: name, toolLoading: .eager)
    }

    /// Selects when this session exposes tools from the authorized resource.
    public func acpMCPServer(named name: String, toolLoading: DSHMCPToolLoading) async throws -> DSHValue {
        guard let endpoint = configuration.resource,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.utf8.count <= 128,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw DSHOAuthError.invalidConfiguration
        }
        let authorization = try await authorizationHeader(for: endpoint)
        return toolLoading.declaration([
            "type": .string("http"), "name": .string(name), "url": .string(endpoint.absoluteString),
            "headers": .array([.object(["name": .string("Authorization"), "value": .string(authorization)])])
        ])
    }

    /// Blocks local use before closing the relay and revoking credentials. Failures leave a retryable revocation record.
    public func disconnect(
        closeAccess: @Sendable () async throws -> Void = {}
    ) async throws {
        try DSHOAuthMutationGate.shared.acquire(scopeKey)
        defer { DSHOAuthMutationGate.shared.release(scopeKey) }
        pending = nil
        guard let record = try record() else { return }
        try save(record.token, revoking: true)
        try await closeAccess()
        guard let endpoint = configuration.revocationEndpoint else { throw DSHOAuthError.revocationUnavailable }

        if let refresh = record.token.refresh {
            try await revoke(refresh, hint: "refresh_token", endpoint: endpoint)
        }
        try await revoke(record.token.access, hint: "access_token", endpoint: endpoint)
        try storage.remove()
    }

    /// Removes the local grant after the host has closed access. A remote grant, if present, retains its provider state.
    public func forget(
        closeAccess: @Sendable () async throws -> Void = {}
    ) async throws {
        try DSHOAuthMutationGate.shared.acquire(scopeKey)
        defer { DSHOAuthMutationGate.shared.release(scopeKey) }
        pending = nil
        if let record = try record() { try save(record.token, revoking: true) }
        try await closeAccess()
        try storage.remove()
    }

    private func isCurrent(_ request: Pending) -> Bool {
        request.expiresAt > Date() && request.uptimeDeadline > ProcessInfo.processInfo.systemUptime
    }

    private func validateCallback(_ callback: URL, for request: Pending) throws -> [String: String] {
        guard callback.absoluteString.utf8.count <= 16_384,
              var parts = URLComponents(url: callback, resolvingAgainstBaseURL: true),
              parts.fragment == nil, let query = parts.queryItems else { throw DSHOAuthError.invalidCallback }
        parts.percentEncodedQuery = nil
        guard parts.url?.absoluteString == configuration.redirectURI.absoluteString else { throw DSHOAuthError.invalidCallback }
        var parameters: [String: String] = [:]
        for item in query {
            guard let value = item.value, parameters.updateValue(value, forKey: item.name) == nil else {
                throw DSHOAuthError.invalidCallback
            }
        }
        guard parameters["state"] == request.state,
              (parameters["code"] != nil) != (parameters["error"] != nil) else { throw DSHOAuthError.invalidCallback }
        if configuration.requiresIssuerInCallback || parameters["iss"] != nil {
            guard parameters["iss"] == configuration.issuer.absoluteString else { throw DSHOAuthError.invalidCallback }
        }
        return parameters
    }

    private func requestToken(fields: [(String, String)], previous: Token? = nil) async throws -> Token {
        var parameters = fields + [("client_id", configuration.clientID)]
        if let resource = configuration.resource { parameters.append(("resource", resource.absoluteString)) }
        let data = try await send(endpoint: configuration.tokenEndpoint, fields: parameters, expectsJSON: true)
        guard let response = try? JSONDecoder().decode(TokenResponse.self, from: data),
              response.token_type.lowercased() == "bearer", Self.validBearer(response.access_token),
              (response.refresh_token.map(Self.validSecret) ?? true),
              (response.expires_in.map { (1...315_360_000).contains($0) } ?? true) else {
            throw DSHOAuthError.invalidTokenResponse
        }
        let allowedScopes = previous?.scopes ?? configuration.scopes
        let scopes = response.scope.map { $0.split(separator: " ").map(String.init) } ?? allowedScopes
        guard Set(scopes).isSubset(of: Set(allowedScopes)), Set(scopes).count == scopes.count else {
            throw DSHOAuthError.invalidTokenResponse
        }
        return Token(access: response.access_token, refresh: response.refresh_token ?? previous?.refresh,
                     expiresAt: response.expires_in.map { Date().addingTimeInterval(TimeInterval($0)) }, scopes: scopes.sorted())
    }

    private func revoke(_ token: String, hint: String, endpoint: URL) async throws {
        _ = try await send(endpoint: endpoint, fields: [
            ("client_id", configuration.clientID), ("token", token), ("token_type_hint", hint)
        ], expectsJSON: false)
    }

    private func send(endpoint: URL, fields: [(String, String)], expectsJSON: Bool) async throws -> Data {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if expectsJSON { request.setValue("application/json", forHTTPHeaderField: "Accept") }
        request.httpBody = Data(fields.map { Self.form($0.0) + "=" + Self.form($0.1) }.joined(separator: "&").utf8)
        return try await transport(request, expectsJSON)
    }

    private func record() throws -> Record? {
        guard let data = try storage.load() else { return nil }
        return try JSONDecoder().decode(Record.self, from: data)
    }

    private func save(_ token: Token, revoking: Bool) throws {
        try storage.save(JSONEncoder().encode(Record(token: token, revoking: revoking)))
    }

    private static func randomURLSafe() throws -> String {
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { memory in
            guard let base = memory.baseAddress else { return errSecAllocate }
            return SecRandomCopyBytes(kSecRandomDefault, memory.count, base)
        }
        guard status == errSecSuccess else { throw DSHKeychainError(status: status) }
        return base64URL(bytes)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func form(_ value: String) -> String {
        var result = ""
        for byte in value.utf8 {
            switch byte {
            case 48...57, 65...90, 97...122, 42, 45, 46, 95: result.unicodeScalars.append(UnicodeScalar(byte))
            case 32: result.append("+")
            default: result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }

    private static func validSecret(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 8_192 && token.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func validBearer(_ token: String) -> Bool {
        guard validSecret(token) else { return false }
        let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        return !parts[0].isEmpty &&
            parts[0].utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                [43, 45, 46, 47, 95, 126].contains($0) } &&
            (parts.count == 1 || parts[1].allSatisfy { $0 == "=" })
    }
}

private final class DSHOAuthMutationGate: @unchecked Sendable {
    static let shared = DSHOAuthMutationGate()
    private let lock = NSLock()
    private var held: Set<String> = []

    func isHeld(_ scope: String) -> Bool {
        lock.withLock { held.contains(scope) }
    }

    func acquire(_ scope: String) throws {
        guard lock.withLock({ held.insert(scope).inserted }) else { throw DSHOAuthError.operationInProgress }
    }

    func release(_ scope: String) {
        _ = lock.withLock { held.remove(scope) }
    }
}

final class DSHOAuthHTTPTransport: Sendable {
    private let session: URLSession

    init(delegate: URLSessionTaskDelegate = RejectRedirects()) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 45
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, expectsJSON: Bool) async throws -> Data {
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw DSHOAuthError.tokenRejected }
            guard expectsJSON else { return Data() }
            guard http.mimeType?.lowercased() == "application/json" else { throw DSHOAuthError.invalidTokenResponse }
            var body = Data()
            for try await byte in bytes {
                guard body.count < 65_536 else { throw DSHOAuthError.invalidTokenResponse }
                body.append(byte)
            }
            return body
        } catch let error as DSHOAuthError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw DSHOAuthError.transportFailed
        }
    }

    final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
