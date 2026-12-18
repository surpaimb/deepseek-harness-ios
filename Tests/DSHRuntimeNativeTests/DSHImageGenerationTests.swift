import Foundation
import ImageIO
import Security
import XCTest
@testable import DSHRuntime

final class DSHImageGenerationTests: XCTestCase {
    func testProviderConfigurationPinsHTTPSModelEndpoint() throws {
        for malformed in ["http://127.0.0.1/v1", "https://user@example.invalid/v1",
                          "https://example.invalid/v1?api_key=other", "https://example.invalid/v1#fragment"] {
            XCTAssertThrowsError(try DSHImageGenerationConfiguration(baseURL: URL(string: malformed)!, model: "demo"))
        }
        let base = try XCTUnwrap(URL(string: "https://example.invalid/v1"))
        XCTAssertThrowsError(try DSHImageGenerationConfiguration(baseURL: base, model: "model with spaces"))
        let configuration = try DSHImageGenerationConfiguration(baseURL: base, model: "example/model")
        XCTAssertEqual(configuration.endpoint.absoluteString, "https://example.invalid/v1/images/generations")
    }

    @MainActor
    func testOfficialDSHApprovedImageGenerationOverTLS() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["DSH_IMAGE_FIXTURE_PORT"].flatMap(Int.init),
              let token = environment["DSH_IMAGE_FIXTURE_TOKEN"],
              let modelAddress = environment["DSH_IMAGE_FIXTURE_CHAT"].flatMap(URL.init(string:)),
              let providerAddress = environment["DSH_IMAGE_FIXTURE_PROVIDER"].flatMap(URL.init(string:)),
              let certificate = environment["DSH_IMAGE_FIXTURE_CERTIFICATE"] else {
            throw XCTSkip("Run scripts/smoke-image-generation.mjs for the local HTTPS and DSH fixture.")
        }
        let client = try DSHClient(port: port, token: token)
        let workspace = try DSHWorkspace(id: "image-generation-fixture-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        let anchor = try Data(contentsOf: URL(fileURLWithPath: certificate))
        let transport = DSHImageGenerationTransport { space in
            guard space.host == "127.0.0.1", let trust = space.serverTrust,
                  let cert = SecCertificateCreateWithData(nil, anchor as CFData),
                  SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, space.host as CFString)) == errSecSuccess,
                  SecTrustSetAnchorCertificates(trust, [cert] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                  SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
                  SecTrustEvaluateWithError(trust, nil) else { return nil }
            return URLCredential(trust: trust)
        }
        let configuration = try DSHImageGenerationConfiguration(baseURL: providerAddress, model: "fixture-image-model",
                                                                size: .square, inlineResponse: .requestBase64)
        let generator = DSHImageGenerator(configuration: configuration, workspace: workspace,
                                          credentials: .ephemeralAPIKey("synthetic-image-key"), transport: transport)
        let approvals = ImageFixtureApprovals()
        let tool = generator.hostTool { preview in
            approvals.previews.append(preview)
            return preview.prompt != "native-denied"
        }
        try await client.initialize(workspace: workspace.rootURL,
                                    model: .init(provider: "anthropic-compatible", model: "fixture-chat-model",
                                                 baseURL: modelAddress, apiKey: "synthetic-chat-key"), tools: [tool])
        let dispatcher = DSHHostToolDispatcher(tools: [tool])
        let events: AsyncThrowingStream<DSHMessage, Error>
        do { events = try await client.events() }
        catch { throw ImageFixtureFailure("Cannot open official DSH events: \(error)") }
        let reader = Task {
            do {
                for try await message in events where !dispatcher.handle(message, client: client) {
                    guard message.method == "approval/request", let id = message.id,
                          message.params?["toolName"]?.string == DSHImageGenerator.toolName else { continue }
                    approvals.ordinaryCount += 1
                    try await client.approve(requestID: id, decision: approvals.allowOrdinary ? .allowOnce : .reject)
                }
            } catch {
                if !Task.isCancelled { approvals.readerFailure = String(describing: error) }
            }
        }
        defer { reader.cancel() }

        try await runTurn("ordinary-denied", client: client)
        XCTAssertEqual(approvals.ordinaryCount, 1)
        XCTAssertEqual(approvals.previews.count, 0)
        approvals.allowOrdinary = true
        try await runTurn("native-denied", client: client)
        XCTAssertEqual(approvals.previews.map(\.prompt), ["native-denied"])
        let before = try await workspace.list()
        XCTAssertFalse(before.contains { $0.name == "generated-images" })

        let imagePrompt = "  画一只蓝色的猫 🐈\n左边有太阳。  "
        try await runTurn("valid-media", client: client)
        let first = try await workspace.list("generated-images")
        XCTAssertEqual(first.count, 1)
        let file = try XCTUnwrap(first.first)
        XCTAssertEqual(file.kind, .file)
        XCTAssertTrue(file.name.hasSuffix(".png"))
        let bytes = try await workspace.read("generated-images/\(file.name)")
        let source = try XCTUnwrap(CGImageSourceCreateWithData(bytes as CFData, nil))
        let rendered = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(rendered.width, 1024)
        XCTAssertEqual(rendered.height, 1024)

        try await runTurn("valid-jpeg", client: client)
        let generated = try await workspace.list("generated-images")
        XCTAssertEqual(generated.count, 2)
        let jpeg = try XCTUnwrap(generated.first { $0.name.hasSuffix(".jpg") })
        let jpegBytes = try await workspace.read("generated-images/\(jpeg.name)")
        let jpegSource = try XCTUnwrap(CGImageSourceCreateWithData(jpegBytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(jpegSource) as String?, "public.jpeg")
        XCTAssertNil(jpegBytes.range(of: Data("synthetic fixture metadata".utf8)))

        for refusal in ["url-only", "redirect", "invalid-pixels", "wrong-size", "oversized-json"] {
            try await runTurn(refusal, client: client)
            let files = try await workspace.list("generated-images")
            XCTAssertEqual(files, generated, refusal)
        }
        XCTAssertEqual(approvals.ordinaryCount, 9)
        XCTAssertNil(approvals.readerFailure)
        XCTAssertEqual(approvals.previews.map(\.prompt),
                       ["native-denied", imagePrompt, "valid-jpeg", "url-only", "redirect", "invalid-pixels", "wrong-size", "oversized-json"])
        XCTAssertTrue(approvals.previews.allSatisfy {
            $0.configuration.endpoint == configuration.endpoint && $0.configuration.model == "fixture-image-model" &&
                $0.configuration.size == .square && $0.configuration.inlineResponse == .requestBase64
        })
    }

    private func runTurn(_ prompt: String, client: DSHClient) async throws {
        do {
            let sessionID = try await client.createSession()
            try await client.prompt(prompt, sessionID: sessionID)
            try await client.call("session/wait", params: ["sessionId": .string(sessionID)])
        } catch { throw ImageFixtureFailure("DSH fixture turn \(prompt) failed: \(error)") }
    }
}

@MainActor
private final class ImageFixtureApprovals {
    var allowOrdinary = false
    var ordinaryCount = 0
    var previews: [DSHImageGenerationPreview] = []
    var readerFailure: String?
}

private struct ImageFixtureFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
