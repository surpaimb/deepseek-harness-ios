import DSHRuntime
import UIKit

@MainActor
enum FFmpegPadCheck {
    struct Failure: LocalizedError {
        let check: String
        var errorDescription: String? { check }
    }

    private static let input = ["-i", "filter-pattern.mp4"]
    private static let palette = "pad=160:112:16:8:0x20A060"

    static func verify(_ media: DSHMediaWorkspaceTool, source: Data) async throws {
        let workspace = media.workspace
        let command = DSHMediaCommand(media: media)
        let still = ["-an", "-frames:v", "1"]
        let original = try image(await media.processor.run(.firstFrame, data: source))
        let path = "media-results/padded.png"
        let args = input + ["-vf", palette] + still + [path]
        let result = try await command.run(.ffmpeg, arguments: args)
        try require(result.exitCode == 0 && result.outputPath == path, "PNG pad command failed: \(result.stderr)")
        let png = try await workspace.read(path)
        let padded = try image(png)
        try require(padded.width == 160 && padded.height == 112, "Padded PNG did not have the requested canvas")
        try assertPixel(padded, x: 4, y: 4, expected: [32, 160, 96, 255], tolerance: 6)
        for (x, y) in [(8, 8), (56, 27), (118, 72)] {
            try assertPixel(padded, x: x + 16, y: y + 8, expected: pixel(original, x: x, y: y), tolerance: 2)
        }

        let chainPath = "media-results/pad-chain.png"
        let chain = input + ["-vf", "transpose=clock,pad=112:160:16:8,scale=56:80"] + still + [chainPath]
        try require(await command.run(.ffmpeg, arguments: chain).exitCode == 0, "Pad did not compose with rotation and scale")
        let chained = try image(await workspace.read(chainPath))
        try require(chained.width == 56 && chained.height == 80, "Later scale did not receive padded dimensions")
        try assertPixel(chained, x: 2, y: 2, expected: [0, 0, 0, 255], tolerance: 2)

        let videoPath = "media-results/padded.mp4"
        let videoArgs = input + ["-vf", palette, "-c:v", "mpeg4", "-c:a", "copy", videoPath]
        let video = try await command.run(.ffmpeg, arguments: videoArgs)
        try require(video.exitCode == 0 && video.outputPath == videoPath, "Pad MP4 with AAC failed: \(video.stderr)")
        try await verifyVideo(try await workspace.read(videoPath), source: source, processor: media.processor)

        let rejectedPath = "media-results/invalid-pad.png"
        for (filter, code) in [("pad=iw+32:112:16:8", 2), ("pad=160:112:16:8:blue@0.5", 2),
                               ("pad=160:112:16:8:random", 2), ("pad=120:112:0:0", 1),
                               ("pad=160:112:40:8", 1), ("pad=160:112:17:8", 1)] {
            let refuted = try await command.run(.ffmpeg, arguments: input + ["-vf", filter] + still + [rejectedPath])
            try require(refuted.exitCode == code && refuted.outputPath == nil, "Expected rejection for \(filter)")
        }
        let duplicate = try await command.run(.ffmpeg, arguments: args)
        let artifacts = try await workspace.list("media-results")
        try require(duplicate.exitCode != 0 && !artifacts.contains { $0.name == "invalid-pad.png" },
                    "Rejected command published an output")
        let storedOutput = try await workspace.read(path)
        let storedSource = try await workspace.read("filter-pattern.mp4")
        try require(storedOutput == png && storedSource == source, "Pad command changed existing bytes")
    }

    static func verifyApproval(_ client: DSHClient, dispatcher: DSHHostToolDispatcher, media: DSHMediaWorkspaceTool) async throws {
        for (prompt, allowed, answer) in [("deny ffmpeg video pad", false, "command denial verified"),
                                         ("approve ffmpeg video pad", true, "command output verified")] {
            let session = try await client.createSession()
            let events = try await client.events()
            try await client.prompt(prompt, sessionID: session)
            var approval = false, invoked = false, finished = false
            var response = ""
            for try await event in events where event.sessionID == session {
                switch event.method {
                case "approval/request":
                    guard !approval, let id = event.id,
                          event.params?["toolName"]?.string == "host_workspace_media_command" else {
                        throw Failure(check: "Unexpected padding approval")
                    }
                    approval = true
                    try await client.approve(requestID: id, decision: allowed ? .allowOnce : .reject)
                case "tool/execute":
                    try require(approval && allowed && !invoked, "Padding dispatched before user approval")
                    invoked = dispatcher.handle(event, client: client)
                case "session.assistant-stream":
                    response += event.params?["frame"]?["chunk"]?["text"]?.string ?? ""
                case "session.event" where event.params?["event"]?["type"]?.string == "turn/end":
                    finished = true
                default: break
                }
                if finished { break }
            }
            try require(finished && approval && invoked == allowed && response.contains(answer), "Unexpected DSH padding outcome")
        }
        let items = try await media.workspace.list("media-results")
        try require(!items.contains { $0.name == "denied-pad.png" }, "Denied DSH padding wrote a file")
        let image = try image(await media.workspace.read("media-results/approved-pad.png"))
        try require(image.width == 160 && image.height == 112, "DSH approved a different canvas")
        try assertPixel(image, x: 4, y: 4, expected: [32, 160, 96, 255], tolerance: 6)
    }

    private static func verifyVideo(_ output: Data, source: Data, processor: DSHMediaProcessor) async throws {
        struct Probe: Decodable { let streams: [Stream] }
        struct Stream: Decodable {
            let codec_type: String
            let codec_name: String?
            let width, height: Int?
            let start_time, duration, sample_aspect_ratio: String?
        }
        func streams(_ data: Data) async throws -> (Stream, Stream) {
            let text = try await processor.commandProbe(data: data, streams: true, format: false, json: true)
            let streams = try JSONDecoder().decode(Probe.self, from: Data(text.utf8)).streams
            guard let video = streams.first(where: { $0.codec_type == "video" }),
                  let audio = streams.first(where: { $0.codec_type == "audio" }) else { throw Failure(check: "Pad MP4 tracks") }
            return (video, audio)
        }
        let (video, audio) = try await streams(output)
        let (sourceVideo, sourceAudio) = try await streams(source)
        try require(video.width == 160 && video.height == 112 && video.sample_aspect_ratio == "2:1" && audio.codec_name == "aac",
                    "Pad MP4 did not retain pixel aspect ratio and AAC")
        for (actual, original) in [(video.start_time, sourceVideo.start_time), (audio.start_time, sourceAudio.start_time),
                                  (video.duration, sourceVideo.duration), (audio.duration, sourceAudio.duration)] {
            guard let lhs = actual.flatMap(Double.init), let rhs = original.flatMap(Double.init), abs(lhs - rhs) < 0.004 else {
                throw Failure(check: "Pad MP4 changed audio or video timing")
            }
        }
    }

    private static func image(_ data: Data) throws -> CGImage {
        guard let image = UIImage(data: data)?.cgImage else { throw Failure(check: "Could not decode padding test image") }
        return image
    }

    private static func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { throw Failure(check: "Padding pixel position") }
        var bytes = [UInt8](repeating: 0, count: 4)
        let rendered = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        try require(rendered, "Padding pixel did not render")
        return bytes
    }

    private static func assertPixel(_ image: CGImage, x: Int, y: Int, expected: [UInt8], tolerance: Int) throws {
        let actual = try pixel(image, x: x, y: y)
        try require(zip(actual, expected).allSatisfy { abs(Int($0) - Int($1)) <= tolerance },
                    "Unexpected padding pixel (\(x), \(y)): \(actual), expected \(expected)")
    }

    private static func require(_ condition: Bool, _ check: String) throws {
        guard condition else { throw Failure(check: check) }
    }
}
