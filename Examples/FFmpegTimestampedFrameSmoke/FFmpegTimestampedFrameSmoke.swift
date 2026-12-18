import DSHRuntime
@preconcurrency import DSHFFmpeg
import Foundation
import ImageIO

@main
struct FFmpegTimestampedFrameSmoke {
    private struct Failed: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func main() async {
        do {
            let workspace = try DSHWorkspace(id: "timestamped-frame-\(UUID())")
            defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
            try await verify(workspace: workspace)
        } catch {
            print("FFmpeg timestamped frame check failed: \(error.localizedDescription)")
            exit(1)
        }
    }

    private static func verify(workspace: DSHWorkspace) async throws {
        guard CommandLine.arguments.count == 2 else { throw Failed(message: "A fixture directory is required") }
        let fixtures = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let inputs = ["colors.mp4", "offset.mp4", "lead-audio.mp4"]
        var sources: [String: Data] = [:]
        for name in inputs {
            let bytes = try Data(contentsOf: fixtures.appendingPathComponent(name))
            try await workspace.write(bytes, to: name)
            sources[name] = bytes
        }
        let original = try value(sources["colors.mp4"])
        try await workspace.write(original, to: "unselected.mp4")
        let media = DSHMediaWorkspaceTool(workspace: workspace, selectedFiles: Set(inputs))
        let command = DSHMediaCommand(media: media)
        let baseline = try await command.run(.ffmpeg, arguments: frameArguments(output: "baseline"))
        try require(baseline.exitCode == 0, "First frame command failed: \(baseline.stderr)")
        let first = try await workspace.read("media-results/baseline.png")
        try checkColor(first, channel: 0)

        let zero = try await command.run(.ffmpeg, arguments: frameArguments(start: "0.000", output: "zero"))
        try require(zero.exitCode == 0, "Explicit zero failed")
        try require(try await workspace.read("media-results/zero.png") == first, "Explicit zero changed existing output")
        try require(try await media.processor.run(.firstFrame, data: original) == first, "Existing Swift first-frame API changed")
        try require(try DSHFFmpegProcessor.firstFramePNG(original, cancellation: nil) == first, "Existing native first-frame API changed")

        for (input, position, output, channel) in [
            ("colors.mp4", "0.100", "boundary", 0),
            ("colors.mp4", "0.101", "after-boundary", 1),
            ("colors.mp4", "0.401", "last", 2),
            ("offset.mp4", "0.201", "offset", 1),
            ("lead-audio.mp4", "0.250", "audio-lead", 0),
            ("lead-audio.mp4", "0.271", "after-audio-lead", 1),
        ] {
            let result = try await command.run(.ffmpeg, arguments: frameArguments(input: input, start: position, output: output))
            try require(result.exitCode == 0, "Timestamped command \(output) failed: \(result.stderr)")
            try checkColor(await workspace.read("media-results/\(output).png"), channel: channel)
        }
        let filtered = try await media.processor.extractPNGFrame(original, atMilliseconds: 301, videoFilter: "scale=16:24")
        try checkColor(filtered, channel: 2, width: 16, height: 24)
        let noOverwrite = try await command.run(.ffmpeg, arguments: frameArguments(start: "0.300", output: "zero"))
        try require(noOverwrite.exitCode == 1 && noOverwrite.stderr.contains("already exists"), "Existing output was not protected")
        try require(try await workspace.read("media-results/zero.png") == first, "Previously published bytes changed")
        for position in ["-0.100", "300.001", "0.1001"] {
            let invalid = try await command.run(.ffmpeg, arguments: frameArguments(start: position, output: "invalid"))
            try require(invalid.exitCode == 2 && invalid.outputPath == nil, "Invalid position \(position) was accepted")
        }
        let preInput = try await command.run(.ffmpeg, arguments: ["-ss", "0.200"] + frameArguments(output: "invalid"))
        try require(preInput.exitCode == 2 && preInput.outputPath == nil, "Pre-input seek was accepted")
        for position in ["0.501", "300.000"] {
            let eof = try await command.run(.ffmpeg, arguments: frameArguments(start: position, output: "past-end"))
            try require(eof.exitCode == 1 && eof.outputPath == nil, "Missing frame produced an output")
        }
        let unselected = try await command.run(.ffmpeg, arguments: frameArguments(input: "unselected.mp4", start: "0.300", output: "invalid"))
        try require(unselected.exitCode == 2 && unselected.stderr.contains("Select the input file"), "Unselected path was not rejected")
        let cancellation = DSHFFmpegCancellation()
        cancellation.cancel()
        do {
            _ = try DSHFFmpegProcessor.videoFramePNG(original, atMilliseconds: 400, videoFilter: nil, cancellation: cancellation)
            throw Failed(message: "Cancelled native extraction returned a PNG")
        } catch let failure as Failed { throw failure }
        catch {}

        try await verifyApprovals(media)
        let files = try await workspace.list("media-results")
        try require(Set(files.map(\.name)) == ["baseline.png", "zero.png", "boundary.png", "after-boundary.png",
            "last.png", "offset.png", "audio-lead.png", "after-audio-lead.png", "approved-timestamped.png"],
            "Failed or denied commands left output files")
        for (name, before) in sources {
            try require(try await workspace.read(name) == before, "Input \(name) was modified")
        }
        let report: [String: Any] = [
            "version": DSHFFmpegProcessor.ffmpegVersion, "passed": true,
            "presentationTimeSelection": true, "containerOffset": true, "separateAudioLead": true,
            "zeroMatchesExisting": true, "filtersAndDimensions": true, "invalidAndBeyondEndRejected": true,
            "cancellation": true, "deniedAndApproved": true, "zeroInvalidOutputs": true
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
    }

    private static func frameArguments(input: String = "colors.mp4", start: String? = nil, output: String) -> [String] {
        ["-i", input] + (start.map { ["-ss", $0] } ?? []) + ["-an", "-frames:v", "1", "media-results/\(output).png"]
    }

    private static func checkColor(_ data: Data, channel: Int, width: Int = 32, height: Int = 32) throws {
        let source = try value(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try value(CGImageSourceCreateImageAtIndex(source, 0, nil))
        try require(image.width == width && image.height == height, "Image dimensions did not match")
        let pixel = try value(image.cropping(to: CGRect(x: width / 2, y: height / 2, width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try value(CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                             bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        try require(bytes[channel] > 180 && (0...2).filter { $0 != channel }.allSatisfy { bytes[$0] < 70 },
                    "Wrong frame pixel for RGB channel \(channel): \(bytes)")
    }

    @MainActor
    private static func verifyApprovals(_ media: DSHMediaWorkspaceTool) async throws {
        let environment = ProcessInfo.processInfo.environment
        let port = try value(environment["DSH_TIMED_FRAME_ENGINE_PORT"].flatMap(Int.init))
        let token = try value(environment["DSH_TIMED_FRAME_ENGINE_TOKEN"])
        let model = try value(environment["DSH_TIMED_FRAME_MODEL_PORT"].flatMap(Int.init))
        let engineRoot = try value(environment["DSH_TIMED_FRAME_ENGINE_WORKSPACE"])
        let client = try DSHClient(port: port, token: token)
        let dispatcher = DSHHostToolDispatcher(tools: [media.commandTool])
        try await client.initialize(workspace: URL(fileURLWithPath: engineRoot, isDirectory: true),
                                    model: .init(provider: "openai-compatible", model: "ffmpeg-fixture",
                                                 baseURL: URL(string: "http://127.0.0.1:\(model)/v1"), apiKey: "fixture-key"),
                                    tools: dispatcher.tools)
        for allow in [false, true] {
            let session = try await client.createSession()
            let events = try await client.events()
            try await client.prompt("\(allow ? "approve" : "deny") ffmpeg timestamped PNG", sessionID: session)
            var didAsk = false, didExecute = false, didFinish = false, text = ""
            for try await event in events where event.sessionID == session {
                switch event.method {
                case "approval/request":
                    try require(!didAsk && event.params?["toolName"]?.string == "host_workspace_media_command", "Wrong approval requested")
                    didAsk = true
                    try await client.approve(requestID: value(event.id), decision: allow ? .allowOnce : .reject)
                case "tool/execute":
                    try require(didAsk && allow && !didExecute, "Timestamped frame executed without approval")
                    didExecute = dispatcher.handle(event, client: client)
                case "session.assistant-stream":
                    text += event.params?["frame"]?["chunk"]?["text"]?.string ?? ""
                case "session.event" where event.params?["event"]?["type"]?.string == "turn/end":
                    didFinish = true
                default: break
                }
                if didFinish { break }
            }
            let expected = allow ? "command output verified" : "command denial verified"
            try require(didFinish && didAsk && didExecute == allow && text.contains(expected), "Unexpected DSH approval result")
        }
        try checkColor(await media.workspace.read("media-results/approved-timestamped.png"), channel: 2, width: 16, height: 24)
    }

    private static func value<T>(_ optional: T?) throws -> T {
        guard let optional else { throw Failed(message: "Expected a fixture value") }
        return optional
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failed(message: message) }
    }
}
