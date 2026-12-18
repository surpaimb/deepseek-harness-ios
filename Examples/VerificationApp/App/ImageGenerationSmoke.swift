#if DEBUG && targetEnvironment(simulator)
import DSHRuntime
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ImageGenerationSmokeView: View {
    private let runID: UUID
    private let chatPort: Int
    private let imagePort: Int
    private let editing: Bool
    @State private var status = "Testing workspace images"

    init?(arguments: [String]) {
        guard let flag = arguments.firstIndex(of: "--dsh-image-generation-smoke") else { return nil }
        let values = Array(arguments.dropFirst(flag + 1))
        let editing = values.count == 4 && values[3] == "edit"
        guard values.count == 3 || editing, let runID = UUID(uuidString: values[0]),
              let chatPort = Int(values[1]), (1024...65535).contains(chatPort),
              let imagePort = Int(values[2]), (1024...65535).contains(imagePort) else { return nil }
        self.runID = runID
        self.chatPort = chatPort
        self.imagePort = imagePort
        self.editing = editing
    }

    var body: some View {
        Text(status).padding().task { status = await run() }
    }

    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        let error: String?
    }

    private func run() async -> String {
        let directory = URL.documentsDirectory.appendingPathComponent("DSHImageGenerationSmoke", isDirectory: true)
            .appendingPathComponent(runID.uuidString, isDirectory: true)
        var checks: [String: Bool] = [:]
        var failure: String?
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await exercise(in: directory, checks: &checks)
        } catch {
            failure = error.localizedDescription
        }
        let passed = failure == nil && !checks.isEmpty && checks.values.allSatisfy { $0 }
        let report = Report(passed: passed, checks: checks, error: failure)
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: directory.appendingPathComponent("report.json"), options: .atomic)
        } catch {
            return "Could not write image report"
        }
        let feature = editing ? "Image editing" : "Image generation"
        return "\(feature) \(passed ? "passed" : "failed")"
    }

    private func exercise(in directory: URL, checks: inout [String: Bool]) async throws {
        let runtime = VerificationRuntimeProfile.makeRuntime(
            dataDirectory: directory.appendingPathComponent("Runtime", isDirectory: true)
        )
        let client = try await runtime.start()
        let info = try await client.call("runtime/info")
        checks["embeddedNode"] = VerificationRuntimeProfile.matches(info)

        let workspace = try DSHWorkspace(id: "workspace-image-ios-\(runID.uuidString)")
        let configuration = try DSHImageGenerationConfiguration(
            baseURL: URL(string: "https://127.0.0.1:\(imagePort)/relay/v1")!, model: "fixture-image-model",
            size: .square, inlineResponse: .requestBase64
        )
        if editing {
            try await exerciseEditing(client: client, workspace: workspace, configuration: configuration, checks: &checks)
        } else {
            try await exerciseGeneration(client: client, workspace: workspace, configuration: configuration, checks: &checks)
        }
    }

    private func exerciseGeneration(client: DSHClient, workspace: DSHWorkspace,
                                    configuration: DSHImageGenerationConfiguration, checks: inout [String: Bool]) async throws {
        let generator = DSHImageGenerator(configuration: configuration, workspace: workspace,
                                          credentials: .ephemeralAPIKey("synthetic-image-key"))
        let approvals = ImageGenerationSmokeApprovals()
        let tool = generator.hostTool { preview in
            approvals.previews.append(preview)
            return preview.prompt != "native-denied"
        }
        let reader = try await startTool(tool, client: client, workspace: workspace, approvals: approvals)
        defer { reader.cancel() }

        try await turn("ordinary-denied", using: client)
        checks["ordinaryDenial"] = approvals.ordinaryCount == 1 && approvals.previews.isEmpty
        approvals.allowOrdinary = true
        try await turn("native-denied", using: client)
        let before = try await workspace.list()
        checks["nativeDenial"] = approvals.previews.map(\.prompt) == ["native-denied"] &&
            !before.contains { $0.name == "generated-images" }

        try await turn("valid-media", using: client)
        try await turn("valid-jpeg", using: client)
        let generated = try await workspace.list("generated-images")
        let png = try await image(in: generated, workspace: workspace, pathExtension: ".png", type: "public.png")
        let jpeg = try await image(in: generated, workspace: workspace, pathExtension: ".jpg", type: "public.jpeg")
        checks["scopedImageOutput"] = generated.count == 2 && png.valid && jpeg.valid
        checks["strippedJPEGMetadata"] = jpeg.valid &&
            jpeg.bytes.range(of: Data("synthetic fixture metadata".utf8)) == nil

        var filesUnchanged = true
        let invalid = ["url-only", "redirect", "invalid-pixels", "wrong-size", "oversized-json"]
        for command in invalid {
            try await turn(command, using: client)
            if try await workspace.list("generated-images") != generated { filesUnchanged = false }
        }
        checks["blockedInvalidResponses"] = filesUnchanged
        checks["allOrdinaryApprovals"] = approvals.ordinaryCount == 9 && !approvals.eventError
        checks["immutableNativePreview"] = approvals.previews.map(\.prompt) ==
            ["native-denied", "  画一只蓝色的猫 🐈\n左边有太阳。  ", "valid-jpeg"] + invalid &&
            approvals.previews.allSatisfy {
                $0.configuration.endpoint == configuration.endpoint && $0.configuration.model == "fixture-image-model" &&
                    $0.configuration.size == .square && $0.configuration.inlineResponse == .requestBase64
            }
    }

    private func exerciseEditing(client: DSHClient, workspace: DSHWorkspace,
                                 configuration: DSHImageGenerationConfiguration, checks: inout [String: Bool]) async throws {
        let original = try fixtureImage([16, 32, 64, 255, 80, 12, 21, 255])
        let replacement = try fixtureImage([200, 30, 60, 255, 80, 12, 21, 255])
        let mask = try fixtureImage([0, 0, 0, 255, 0, 0, 0, 0])
        let smallMask = try fixtureImage([0, 0, 0, 0])
        let jpeg = try fixtureImage([128, 128, 128, 255, 128, 128, 128, 255], type: .jpeg)
        for (path, data) in [("原图.png", original), ("mask.png", mask), ("small-mask.png", smallMask), ("source.jpg", jpeg)] {
            try await workspace.write(data, to: path)
        }
        let reviewedPrompt = "  给照片加一点蓝色。\nKeep the selected region.  "
        let approvals = ImageGenerationSmokeApprovals()
        let editor = DSHImageEditor(configuration: configuration, workspace: workspace,
                                    credentials: .ephemeralAPIKey("synthetic-image-key"))
        let tool = editor.hostTool { prompt in
            approvals.selections.append(prompt)
            switch prompt {
            case "edit-selection-denied": return nil
            case "edit-invalid-source": return .init(sourcePath: "../outside.png")
            case "edit-opaque-mask": return .init(sourcePath: "原图.png", maskPath: "原图.png")
            case "edit-wrong-mask-size": return .init(sourcePath: "原图.png", maskPath: "small-mask.png")
            case reviewedPrompt: return .init(sourcePath: "原图.png", maskPath: "mask.png")
            default: return .init(sourcePath: "source.jpg")
            }
        } confirm: { preview in
            approvals.edits.append(preview)
            if preview.prompt == reviewedPrompt {
                // The fixture checks the old pixels even though both paths change during confirmation.
                try await workspace.write(replacement, to: "原图.png", replaceExisting: true)
                try await workspace.write(original, to: "mask.png", replaceExisting: true)
            }
            return preview.prompt != "edit-native-denied"
        }
        let reader = try await startTool(tool, client: client, workspace: workspace, approvals: approvals)
        defer { reader.cancel() }

        try await turn("edit-ordinary-denied", using: client)
        checks["ordinaryDenial"] = approvals.ordinaryCount == 1 && approvals.selections.isEmpty
        approvals.allowOrdinary = true
        for command in ["edit-selection-denied", "edit-native-denied", "edit-invalid-source", "edit-opaque-mask", "edit-wrong-mask-size"] {
            try await turn(command, using: client)
        }
        let before = try await workspace.list()
        checks["selectionConfirmationAndMaskRejections"] = approvals.edits.map(\.prompt) == ["edit-native-denied"] &&
            !before.contains { $0.name == "generated-images" }

        try await turn("edit-source-changed", using: client)
        let afterMasked = try await workspace.list("generated-images")
        let updatedSource = try await workspace.read("原图.png")
        let updatedMask = try await workspace.read("mask.png")
        let preview = approvals.edits.last
        checks["immutableReviewedSourceAndMask"] = afterMasked.count == 1 && updatedSource == replacement &&
            updatedMask == original && preview?.endpoint.path == "/relay/v1/images/edits" &&
            preview?.prompt == reviewedPrompt && preview?.source.path == "原图.png" && preview?.mask?.path == "mask.png"

        try await turn("edit-jpeg-source", using: client)
        let edited = try await workspace.list("generated-images")
        let valid = try await image(in: edited, workspace: workspace, pathExtension: ".png", type: "public.png")
        checks["scopedNewImages"] = edited.count == 2 && valid.valid && edited.allSatisfy { $0.name.hasSuffix(".png") }
        try await turn("edit-url-only", using: client)
        try await turn("edit-redirect", using: client)
        let final = try await workspace.list("generated-images")
        checks["blockedRemoteURLsAndRedirects"] = final == edited
        checks["allOrdinaryApprovals"] = approvals.ordinaryCount == 10 && !approvals.eventError
    }

    private func startTool(_ tool: DSHHostTool, client: DSHClient, workspace: DSHWorkspace,
                           approvals: ImageGenerationSmokeApprovals) async throws -> Task<Void, Never> {
        let dispatcher = DSHHostToolDispatcher(tools: [tool])
        try await client.initialize(workspace: workspace.rootURL, model: .init(
            provider: "anthropic-compatible", model: "fixture-chat-model",
            baseURL: URL(string: "http://127.0.0.1:\(chatPort)"), apiKey: "synthetic-chat-key"
        ), tools: [tool])
        let events = try await client.events()
        return Task {
            do {
                for try await message in events where !dispatcher.handle(message, client: client) {
                    guard message.method == "approval/request", let id = message.id,
                          message.params?["toolName"]?.string == tool.name else { continue }
                    approvals.ordinaryCount += 1
                    try await client.approve(requestID: id, decision: approvals.allowOrdinary ? .allowOnce : .reject)
                }
            } catch {
                if !Task.isCancelled { approvals.eventError = true }
            }
        }
    }

    private func fixtureImage(_ pixels: [UInt8], type: UTType = .png) throws -> Data {
        let output = NSMutableData()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: pixels.count / 4, height: 1, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: pixels.count, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: [.byteOrder32Big, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)],
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
        return output as Data
    }

    private func turn(_ prompt: String, using client: DSHClient) async throws {
        let sessionID = try await client.createSession()
        try await client.prompt(prompt, sessionID: sessionID)
        try await client.call("session/wait", params: ["sessionId": .string(sessionID)])
    }

    private func image(in entries: [DSHWorkspaceEntry], workspace: DSHWorkspace,
                       pathExtension: String, type: String) async throws -> (valid: Bool, bytes: Data) {
        guard let entry = entries.first(where: { $0.kind == .file && $0.name.hasSuffix(pathExtension) }) else {
            return (false, Data())
        }
        let bytes = try await workspace.read("generated-images/\(entry.name)")
        let source = CGImageSourceCreateWithData(bytes as CFData, nil)
        let decoded = source.flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        return (decoded?.width == 1024 && decoded?.height == 1024 &&
                source.flatMap(CGImageSourceGetType) as String? == type, bytes)
    }
}

@MainActor
private final class ImageGenerationSmokeApprovals {
    var allowOrdinary = false
    var ordinaryCount = 0
    var eventError = false
    var previews: [DSHImageGenerationPreview] = []
    var selections: [String] = []
    var edits: [DSHImageEditPreview] = []
}
#endif
