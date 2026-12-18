import Foundation

public enum DSHOAuthError: Error, Equatable, LocalizedError, Sendable {
    case invalidConfiguration
    case existingGrant
    case authorizationInProgress
    case authorizationExpired
    case invalidCallback
    case authorizationDenied
    case browserUnavailable
    case operationInProgress
    case disconnected
    case refreshUnavailable
    case revocationUnavailable
    case invalidTokenResponse
    case tokenRejected
    case transportFailed

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "The connector's OAuth configuration is invalid."
        case .existingGrant: return "Disconnect the existing grant before opening a new authorization request."
        case .authorizationInProgress: return "The connector already has an authorization request."
        case .authorizationExpired: return "The authorization request expired. Open a new authorization request."
        case .invalidCallback: return "The callback does not match this connector's authorization request."
        case .authorizationDenied: return "The authorization server declined the request."
        case .browserUnavailable: return "The system authentication session could not be started."
        case .operationInProgress: return "The connector is updating its authorization."
        case .disconnected: return "The connector is disconnected."
        case .refreshUnavailable: return "The connector needs a new authorization."
        case .revocationUnavailable: return "The provider has no configured revocation endpoint."
        case .invalidTokenResponse: return "The authorization server returned an invalid token response."
        case .tokenRejected: return "The authorization server rejected the credential request."
        case .transportFailed: return "The authorization server could not be reached securely."
        }
    }
}

/// OAuth metadata selected and trusted by the host for one public OAuth client.
public struct DSHOAuthConfiguration: Sendable {
    public let id: String
    public let issuer: URL
    public let authorizationEndpoint: URL
    public let tokenEndpoint: URL
    public let revocationEndpoint: URL?
    public let clientID: String
    public let redirectURI: URL
    public let resource: URL?
    public let scopes: [String]
    public let requiresIssuerInCallback: Bool

    /// Pass the exact HTTPS MCP endpoint as the resource to use the ACP MCP adapter.
    /// If the server does not support RFC 9207, each issuer must have a distinct registered redirect URI.
    public init(
        id: String, issuer: URL, authorizationEndpoint: URL, tokenEndpoint: URL, revocationEndpoint: URL? = nil,
        clientID: String, redirectURI: URL, resource: URL? = nil, scopes: [String] = [],
        requiresIssuerInCallback: Bool = true
    ) throws {
        guard Self.identifier(id), Self.identifier(clientID),
              Self.secureComponents(issuer)?.percentEncodedQuery == nil,
              Self.secureComponents(issuer) != nil,
              let authorization = Self.secureComponents(authorizationEndpoint),
              Self.secureComponents(tokenEndpoint) != nil,
              revocationEndpoint.map({ Self.secureComponents($0) != nil }) ?? true,
              resource.map({ Self.secureComponents($0) != nil }) ?? true,
              Self.validRedirect(redirectURI),
              scopes.count <= 32, scopes.allSatisfy(Self.scope),
              Set(scopes).count == scopes.count else { throw DSHOAuthError.invalidConfiguration }
        let queryNames = (authorization.queryItems ?? []).map(\.name)
        guard Set(queryNames).count == queryNames.count,
              Self.authorizationFields.isDisjoint(with: queryNames) else { throw DSHOAuthError.invalidConfiguration }
        self.id = id
        self.issuer = issuer
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.revocationEndpoint = revocationEndpoint
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.resource = resource
        self.scopes = scopes.sorted()
        self.requiresIssuerInCallback = requiresIssuerInCallback
    }

    static let authorizationFields: Set<String> = [
        "response_type", "client_id", "redirect_uri", "state", "code_challenge", "code_challenge_method",
        "scope", "resource", "request", "request_uri", "response_mode"
    ]

    static func identifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 &&
            value.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func scope(_ value: String) -> Bool {
        identifier(value) && !value.contains("\"") && !value.contains("\\")
    }

    static func secureComponents(_ url: URL) -> URLComponents? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              parts.scheme?.lowercased() == "https", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              url.absoluteString.utf8.count <= 4_096, !url.absoluteString.contains("\\"),
              parts.port.map({ (1...65_535).contains($0) }) ?? true else { return nil }
        return parts
    }

    private static func validRedirect(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme, parts.percentEncodedQuery == nil, parts.fragment == nil,
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path.hasPrefix("/"), !parts.path.hasPrefix("//"), parts.path.count > 1 else { return false }
        if scheme == "https" { return secureComponents(url) != nil }
        // Reverse-domain private scheme and a path. Avoid authority and special URL schemes.
        return scheme == scheme.lowercased() && scheme.contains(".") && parts.host == nil &&
            scheme.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || [45, 46].contains($0) }
    }
}

public struct DSHOAuthAuthorization: Sendable {
    public let id: UUID
    public let url: URL
    public let expiresAt: Date
}

public struct DSHOAuthGrant: Codable, Equatable, Sendable {
    public let expiresAt: Date?
    public let scopes: [String]
    public let canRefresh: Bool
}
