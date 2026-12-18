import CryptoKit
import Foundation
import Security
import XCTest
@testable import DSHRuntime

@MainActor
final class ConnectorTests: XCTestCase {
    private let issuer = URL(string: "https://fixture.example.test")!
    private let redirect = URL(string: "com.example.dsh:/connectors/fixture")!
    private let resource = URL(string: "https://fixture.example.test/mcp")!

    private func configuration(revocation: Bool = true, issuerInCallback: Bool = true) throws -> DSHOAuthConfiguration {
        try DSHOAuthConfiguration(
            id: "fixture", issuer: issuer, authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            revocationEndpoint: revocation ? issuer.appendingPathComponent("revoke") : nil,
            clientID: "test+fixture", redirectURI: redirect, resource: resource, scopes: ["read"],
            requiresIssuerInCallback: issuerInCallback
        )
    }

    private func callback(
        _ authorization: DSHOAuthAuthorization, state: String? = nil, code: String = "once+/",
        issuer: URL? = nil, path: URL? = nil, extra: [URLQueryItem] = []
    ) -> URL {
        let values = URLComponents(url: authorization.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var url = URLComponents(url: path ?? redirect, resolvingAgainstBaseURL: false)!
        url.queryItems = [
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "state", value: state ?? values.first(where: { $0.name == "state" })?.value),
            URLQueryItem(name: "iss", value: (issuer ?? self.issuer).absoluteString)
        ] + extra
        return url.url!
    }

    func testAuthorizationRefreshScopeAndRevocation() async throws {
        let config = try configuration()
        let storage = MemoryStore()
        let fixture = FixtureTransport()
        let connector = DSHOAuthConnector(configuration: config, storage: storage.interface, transport: fixture.transport)
        let authorization = try await connector.beginAuthorization()
        let query = try XCTUnwrap(URLComponents(url: authorization.url, resolvingAgainstBaseURL: false)?.queryItems)
        let values = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(values["client_id"], "test+fixture")
        XCTAssertEqual(values["code_challenge_method"], "S256")
        XCTAssertEqual(values["resource"], resource.absoluteString)
        XCTAssertEqual(values["scope"], "read")
        XCTAssertEqual(values["state"]?.count, 43)
        XCTAssertNotEqual(values["code_challenge"], values["state"])

        let grant = try await connector.completeAuthorization(authorization.id, callback: callback(authorization))
        XCTAssertEqual(grant.scopes, ["read"])
        let before = await fixture.requested()
        let first = try XCTUnwrap(before.first)
        XCTAssertEqual(first["code"], "once+/")
        XCTAssertEqual(first["redirect_uri"], redirect.absoluteString)
        let verifier = try XCTUnwrap(first["code_verifier"])
        XCTAssertEqual(DSHOAuthConnector.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))), values["code_challenge"])

        let reopened = DSHOAuthConnector(configuration: config, storage: storage.interface, transport: fixture.transport)
        let anotherAccount = DSHOAuthConnector(configuration: config, storage: MemoryStore().interface, transport: fixture.transport)
        let resumed = try await reopened.grant()
        let isolated = try await anotherAccount.grant()
        XCTAssertEqual(resumed, grant)
        XCTAssertNil(isolated)
        let server = try await reopened.acpMCPServer(named: "Fixture")
        XCTAssertEqual(server["url"]?.string, resource.absoluteString)
        XCTAssertEqual(server["headers"]?.array?.first?["value"]?.string, "Bearer fixture-1")
        XCTAssertNil(server["_meta"])
        let onDemand = try await reopened.acpMCPServer(named: "Fixture", toolLoading: .onDemand)
        XCTAssertEqual(onDemand["url"], server["url"])
        XCTAssertEqual(onDemand["headers"], server["headers"])
        XCTAssertEqual(onDemand["_meta"]?["com.deepseek.dsh-ios/toolLoading"], .string("on-demand"))
        try await expect(.invalidConfiguration) {
            _ = try await reopened.authorizationHeader(for: resource.appendingPathComponent("other"))
        }
        try await expect(.existingGrant) { _ = try await reopened.beginAuthorization() }
        try await expect(.authorizationExpired) {
            _ = try await connector.completeAuthorization(authorization.id, callback: callback(authorization))
        }

        try await reopened.refresh()
        let rotated = try await reopened.authorizationHeader(for: resource)
        XCTAssertEqual(rotated, "Bearer fixture-2")
        await fixture.failRevocation()
        try await expect(.tokenRejected) { try await reopened.disconnect() }
        let hidden = try await reopened.grant()
        XCTAssertNil(hidden)
        try await expect(.disconnected) { _ = try await reopened.acpMCPServer(named: "Fixture") }
        await fixture.allowRevocation()
        try await reopened.disconnect {
            try await self.expect(.operationInProgress) { _ = try await reopened.beginAuthorization() }
        }
        let requests = await fixture.requested()
        XCTAssertEqual(requests.suffix(2).map { $0["token"] }, ["refresh-2", "fixture-2"])
        XCTAssertNil(try storage.interface.load())
    }

    func testRejectsMismatchedCallbacksWithoutRedeeming() async throws {
        let fixture = FixtureTransport()
        let connector = DSHOAuthConnector(configuration: try configuration(), storage: MemoryStore().interface, transport: fixture.transport)
        let authorization = try await connector.beginAuthorization()
        for url in [
            callback(authorization, state: "other"),
            callback(authorization, issuer: URL(string: "https://other.example.test")!),
            callback(authorization, path: URL(string: "com.example.dsh:/connectors/other")!),
            callback(authorization, extra: [URLQueryItem(name: "code", value: "duplicate")]),
            callback(authorization, extra: [URLQueryItem(name: "error", value: "access_denied")])
        ] {
            try await expect(.invalidCallback) {
                _ = try await connector.completeAuthorization(authorization.id, callback: url)
            }
        }
        let unauthorized = await fixture.requested()
        XCTAssertTrue(unauthorized.isEmpty)
        try await connector.completeAuthorization(authorization.id, callback: callback(authorization))
        let authorized = await fixture.requested()
        XCTAssertEqual(authorized.count, 1)
    }

    func testRevocationWithoutProviderEndpointBlocksUntilExplicitForget() async throws {
        let fixture = FixtureTransport()
        let connector = DSHOAuthConnector(configuration: try configuration(revocation: false),
                                          storage: MemoryStore().interface, transport: fixture.transport)
        let authorization = try await connector.beginAuthorization()
        try await connector.completeAuthorization(authorization.id, callback: callback(authorization))
        try await expect(.revocationUnavailable) { try await connector.disconnect() }
        try await expect(.disconnected) { _ = try await connector.authorizationHeader(for: resource) }
        try await connector.forget()
        let renewed = try await connector.beginAuthorization()
        XCTAssertNotEqual(renewed.id, authorization.id)
    }

    private func expect(_ error: DSHOAuthError, run: () async throws -> Void) async throws {
        do { try await run(); XCTFail("Expected a connector error") }
        catch let failure as DSHOAuthError { XCTAssertEqual(failure, error) }
    }
}

private final class MemoryStore: @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?

    var interface: DSHOAuthConnector.Storage {
        DSHOAuthConnector.Storage(load: { self.lock.withLock { self.data } },
                                  save: { value in self.lock.withLock { self.data = value } },
                                  remove: { self.lock.withLock { self.data = nil } })
    }
}

private actor FixtureTransport {
    private var requests: [[String: String]] = []
    private var revocationFails = false

    nonisolated var transport: DSHOAuthConnector.Transport {
        { request, expectsJSON in try await self.send(request, expectsJSON) }
    }

    func send(_ request: URLRequest, _ expectsJSON: Bool) throws -> Data {
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        var parser = URLComponents()
        parser.percentEncodedQuery = body.replacingOccurrences(of: "+", with: "%20")
        let fields = Dictionary(uniqueKeysWithValues: (parser.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        requests.append(fields)
        if !expectsJSON {
            if revocationFails { throw DSHOAuthError.tokenRejected }
            return Data()
        }
        let number = fields["grant_type"] == "refresh_token" ? 2 : 1
        return Data("""
            {"access_token":"fixture-\(number)","token_type":"Bearer","refresh_token":"refresh-\(number)","expires_in":3600,"scope":"read"}
            """.utf8)
    }

    func requested() -> [[String: String]] { requests }
    func failRevocation() { revocationFails = true }
    func allowRevocation() { revocationFails = false }
}

extension ConnectorTests {
    func testLoopbackTLSACPConnector() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["DSH_OAUTH_FIXTURE_RESOURCE"],
              let anchorPath = env["DSH_OAUTH_FIXTURE_ANCHOR"],
              let declarationPath = env["DSH_OAUTH_FIXTURE_DECLARATION"],
              let revokePath = env["DSH_OAUTH_FIXTURE_REVOKE"] else { throw XCTSkip("Use the opt-in TLS ACP fixture.") }
        let resource = try XCTUnwrap(URL(string: address))
        var issuerParts = try XCTUnwrap(URLComponents(url: resource, resolvingAgainstBaseURL: false))
        issuerParts.path = ""
        let issuer = try XCTUnwrap(issuerParts.url)
        let config = try DSHOAuthConfiguration(
            id: "oauth-integration", issuer: issuer,
            authorizationEndpoint: issuer.appendingPathComponent("authorize"),
            tokenEndpoint: issuer.appendingPathComponent("token"),
            revocationEndpoint: issuer.appendingPathComponent("revoke"),
            clientID: "local-fixture", redirectURI: redirect, resource: resource, scopes: ["read"]
        )
        let certificate = try Data(contentsOf: URL(fileURLWithPath: anchorPath))
        let delegate = try FixtureTLSDelegate(anchor: certificate)
        let transport = DSHOAuthHTTPTransport(delegate: delegate)
        let browser = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { browser.invalidateAndCancel() }
        let connector = DSHOAuthConnector(configuration: config, storage: MemoryStore().interface) { request, expectsJSON in
            try await transport.send(request, expectsJSON: expectsJSON)
        }

        let request = try await connector.beginAuthorization()
        var page = URLRequest(url: request.url)
        page.setValue("application/json", forHTTPHeaderField: "Accept")
        let (body, response) = try await browser.data(for: page)
        let http = try XCTUnwrap(response as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        let responseFields = try JSONDecoder().decode([String: URL].self, from: body)
        let callback = try XCTUnwrap(responseFields["callback"])
        do {
            try await connector.completeAuthorization(request.id, callback: callback)
        } catch {
            XCTFail("Token exchange failed: \(error)")
            throw error
        }
        let declaration = try await connector.acpMCPServer(named: "fixture")
        let output = URL(fileURLWithPath: declarationPath)
        try JSONEncoder().encode(declaration).write(to: output, options: .atomic)
        defer { try? FileManager.default.removeItem(at: output) }

        for _ in 0..<600 where !FileManager.default.fileExists(atPath: revokePath) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: revokePath))
        do {
            try await connector.disconnect()
        } catch {
            XCTFail("Token revocation failed: \(error)")
            throw error
        }
        let grant = try await connector.grant()
        XCTAssertNil(grant)
    }
}

private final class FixtureTLSDelegate: NSObject, URLSessionTaskDelegate {
    private let certificate: SecCertificate

    init(anchor: Data) throws {
        certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, anchor as CFData))
    }

    func urlSession(
        _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard space.host == "127.0.0.1",
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust,
              SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, space.host as CFString)) == errSecSuccess,
              SecTrustSetAnchorCertificates(trust, [certificate] as CFArray) == errSecSuccess,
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
    ) { urlSession(session, didReceive: challenge, completionHandler: completionHandler) }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }
}
