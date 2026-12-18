import Foundation
import ImageIO
import Security
import UniformTypeIdentifiers
import XCTest
@testable import DSHRuntime

final class DSHImageEditingTests: XCTestCase {
    @MainActor
    func testOfficialDSHEditingUsesReviewedWorkspaceSnapshots() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["DSH_IMAGE_FIXTURE_PORT"].flatMap(Int.init),
              let token = environment["DSH_IMAGE_FIXTURE_TOKEN"],
              let chat = environment["DSH_IMAGE_FIXTURE_CHAT"].flatMap(URL.init(string:)),
              let endpoint = environment["DSH_IMAGE_FIXTURE_PROVIDER"].flatMap(URL.init(string:)),
              let certificate = environment["DSH_IMAGE_FIXTURE_CERTIFICATE"] else {
            throw XCTSkip("Run scripts/smoke-image-generation.mjs --edit for the editing fixture.")
        }
        let client = try DSHClient(port: port, token: token)
        let workspace = try DSHWorkspace(id: "image-edit-fixture-\(UUID().uuidString)")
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

        let original = try image([16, 32, 64, 255, 80, 12, 21, 255])
        let replacement = try image([200, 30, 60, 255, 80, 12, 21, 255])
        let mask = try image([0, 0, 0, 255, 0, 0, 0, 0])
        let mismatched = try image([0, 0, 0, 0])
        let jpeg = try image([128, 128, 128, 255, 128, 128, 128, 255], type: .jpeg)
        for (path, bytes) in [("原图.png", original), ("mask.png", mask), ("opaque.png", original),
                             ("small-mask.png", mismatched), ("source.jpg", jpeg)] {
            try await workspace.write(bytes, to: path)
        }
        let canvasBytes = try image(Array(repeating: [UInt8(40), 80, 120, 255], count: 64 * 40).flatMap { $0 }, width: 64)
        try await workspace.write(canvasBytes, to: "canvas.png")
        try await workspace.write(canvasBytes, to: "stale-canvas.png")
        let strokes = [
            DSHImageMaskStroke(mode: .draw, diameter: 0.30, points: [.init(x: 0.2, y: 0.25), .init(x: 0.8, y: 0.25)]),
            DSHImageMaskStroke(mode: .erase, diameter: 0.20, points: [.init(x: 0.5, y: 0.25)]),
        ]
        let canvas = try await DSHImageMaskDraft.load(sourcePath: "canvas.png", in: workspace)
        XCTAssertThrowsError(try canvas.selection(for: [])) { XCTAssertEqual($0 as? DSHImageMaskDraftError, .emptyMask) }
        XCTAssertThrowsError(try canvas.selection(for: [
            .init(mode: .draw, diameter: 0.10, points: [.init(x: 0.5, y: 0.5)]),
            .init(mode: .erase, diameter: 0.30, points: [.init(x: 0.5, y: 0.5)]),
        ])) { XCTAssertEqual($0 as? DSHImageMaskDraftError, .emptyMask) }
        let painted = try canvas.selection(for: strokes)
        XCTAssertTrue(painted.hasMask)
        XCTAssertNil(painted.maskPath)
        let stale = try await DSHImageMaskDraft.load(sourcePath: "stale-canvas.png", in: workspace).selection(for: strokes)
        try await workspace.write(replacement, to: stale.sourcePath, replaceExisting: true)

        let configuration = try DSHImageGenerationConfiguration(baseURL: endpoint, model: "fixture-image-model",
                                                                size: .square, inlineResponse: .requestBase64)
        let editor = DSHImageEditor(configuration: configuration, workspace: workspace,
                                    credentials: .ephemeralAPIKey("synthetic-image-key"), transport: transport)
        let state = ImageEditingFixtureState()
        let reviewedPrompt = "  给照片加一点蓝色。\nKeep the selected region.  "
        let tool = editor.hostTool { prompt in
            state.selections.append(prompt)
            switch prompt {
            case "edit-selection-denied": return nil
            case "edit-invalid-source": return .init(sourcePath: "../outside.png")
            case "edit-opaque-mask": return .init(sourcePath: "原图.png", maskPath: "opaque.png")
            case "edit-wrong-mask-size": return .init(sourcePath: "原图.png", maskPath: "small-mask.png")
            case "edit-stale-painted-mask": return stale
            case "edit-painted-mask": return painted
            case reviewedPrompt: return .init(sourcePath: "原图.png", maskPath: "mask.png")
            default: return .init(sourcePath: "source.jpg")
            }
        } confirm: { preview in
            state.previews.append(preview)
            if preview.prompt == reviewedPrompt {
                // Mutate both names while confirmation is showing. Uploads must use the exact earlier snapshots.
                try await workspace.write(replacement, to: "原图.png", replaceExisting: true)
                try await workspace.write(original, to: "mask.png", replaceExisting: true)
            }
            return preview.prompt != "edit-native-denied"
        }
        try await client.initialize(workspace: workspace.rootURL,
                                    model: .init(provider: "anthropic-compatible", model: "fixture-chat-model",
                                                 baseURL: chat, apiKey: "synthetic-chat-key"), tools: [tool])
        let dispatcher = DSHHostToolDispatcher(tools: [tool])
        let events = try await client.events()
        let reader = Task {
            do {
                for try await event in events where !dispatcher.handle(event, client: client) {
                    guard event.method == "approval/request", let id = event.id,
                          event.params?["toolName"]?.string == DSHImageEditor.toolName else { continue }
                    state.approvalCount += 1
                    try await client.approve(requestID: id, decision: state.allowOrdinary ? .allowOnce : .reject)
                }
            } catch {
                if !Task.isCancelled { state.readerError = String(describing: error) }
            }
        }
        defer { reader.cancel() }

        try await turn("edit-ordinary-denied", using: client)
        XCTAssertEqual(state.approvalCount, 1)
        XCTAssertTrue(state.selections.isEmpty)
        state.allowOrdinary = true
        for command in ["edit-selection-denied", "edit-native-denied", "edit-invalid-source", "edit-opaque-mask", "edit-wrong-mask-size"] {
            try await turn(command, using: client)
        }
        XCTAssertEqual(state.previews.map(\.prompt), ["edit-native-denied"])
        let before = try await workspace.list()
        XCTAssertFalse(before.contains { $0.name == "generated-images" })

        try await turn("edit-source-changed", using: client)
        let first = try await workspace.list("generated-images")
        XCTAssertEqual(first.count, 1)
        let replacementOnDisk = try await workspace.read("原图.png")
        XCTAssertEqual(replacementOnDisk, replacement)
        let opaqueOnDisk = try await workspace.read("mask.png")
        XCTAssertEqual(opaqueOnDisk, original)
        let preview = try XCTUnwrap(state.previews.last)
        XCTAssertEqual(preview.prompt, reviewedPrompt)
        XCTAssertEqual(preview.endpoint.path, "/relay/v1/images/edits")
        XCTAssertEqual(preview.source.path, "原图.png")
        XCTAssertEqual(preview.source.width, 2)
        XCTAssertEqual(preview.mask?.path, "mask.png")

        try await turn("edit-jpeg-source", using: client)
        let edited = try await workspace.list("generated-images")
        XCTAssertEqual(edited.count, 2)
        XCTAssertTrue(edited.allSatisfy { $0.kind == .file && $0.name.hasSuffix(".png") })
        for entry in edited {
            let data = try await workspace.read("generated-images/\(entry.name)")
            let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let result = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
            XCTAssertEqual(result.width, 1024)
            XCTAssertEqual(result.height, 1024)
        }
        for command in ["edit-url-only", "edit-redirect"] {
            try await turn(command, using: client)
            let files = try await workspace.list("generated-images")
            XCTAssertEqual(files, edited)
        }
        let confirmations = state.previews.count
        try await turn("edit-stale-painted-mask", using: client)
        XCTAssertEqual(state.previews.count, confirmations)
        try await turn("edit-painted-mask", using: client)
        XCTAssertEqual(state.previews.last?.mask?.width, 64)
        XCTAssertEqual(state.previews.last?.mask?.height, 40)
        let paintedResults = try await workspace.list("generated-images")
        XCTAssertEqual(paintedResults.count, 3)
        XCTAssertNil(state.readerError)
        XCTAssertEqual(state.approvalCount, 12)
    }

    private func turn(_ prompt: String, using client: DSHClient) async throws {
        let id = try await client.createSession()
        try await client.prompt(prompt, sessionID: id)
        try await client.call("session/wait", params: ["sessionId": .string(id)])
    }

    private func image(_ pixels: [UInt8], type: UTType = .png, width: Int? = nil) throws -> Data {
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let width = width ?? pixels.count / 4
        let image = try XCTUnwrap(CGImage(width: width, height: pixels.count / (width * 4), bitsPerComponent: 8, bitsPerPixel: 32,
                                         bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: [.byteOrder32Big, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)],
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }
}

@MainActor
private final class ImageEditingFixtureState {
    var approvalCount = 0
    var allowOrdinary = false
    var selections: [String] = []
    var previews: [DSHImageEditPreview] = []
    var readerError: String?
}
