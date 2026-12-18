import DSHRuntime
@preconcurrency import DSHFFmpeg
import SwiftUI
import UIKit

@main
struct FFmpegConcatSmoke: App {
    @State private var status = "Checking FFmpeg concat"

    var body: some Scene {
        WindowGroup { Text(status).task { await run() } }
    }

    private struct Failure: LocalizedError {
        let check: String
        var errorDescription: String? { check }
    }

    @MainActor
    private func run() async {
        do {
            let workspace = try DSHWorkspace(id: "media-workspace")
            let paths = ["red clip.mp4", "blue clip.mp4", "wrong-size.mp4", "partial-audio.mp4", "no-audio.mp4",
                         "red-mpeg4.mp4", "blue-mpeg4.mp4", "unselected.mp4"]
            var originals: [String: Data] = [:]
            for path in paths {
                let url = try required(Bundle.main.url(forResource: path, withExtension: nil, subdirectory: "MediaFixtures"))
                let data = try Data(contentsOf: url)
                originals[path] = data
                try await workspace.write(data, to: path)
            }
            let media = DSHMediaWorkspaceTool(workspace: workspace, selectedFiles: Set(paths.dropLast()))
            let command = DSHMediaCommand(media: media)
            let path = "media-results/joined.mp4"
            let result = try await command.run(.ffmpeg, arguments: arguments(output: path))
            try require(result.exitCode == 0 && result.outputPath == path, "Join failed: \(result.stderr)")
            let joined = try await workspace.read(path)
            try await verifyOutput(media.processor, data: joined, audio: true)
            let silent = "media-results/video-only.mp4"
            let resultWithoutAudio = try await command.run(.ffmpeg, arguments: arguments(second: "no-audio.mp4", output: silent, audio: false))
            try require(resultWithoutAudio.exitCode == 0, "Video-only join failed: \(resultWithoutAudio.stderr)")
            try await verifyOutput(media.processor, data: workspace.read(silent), audio: false)
            let mpeg4 = "media-results/mpeg4.mp4"
            let mpeg4Result = try await command.run(.ffmpeg, arguments: arguments(first: "red-mpeg4.mp4", second: "blue-mpeg4.mp4", output: mpeg4))
            try require(mpeg4Result.exitCode == 0, "MPEG-4 Part 2 join failed: \(mpeg4Result.stderr)")
            try await verifyOutput(media.processor, data: workspace.read(mpeg4), audio: false, codec: "mpeg4")
            for (input, expected) in [("wrong-size.mp4", 1), ("partial-audio.mp4", 1), ("no-audio.mp4", 1),
                                      ("unselected.mp4", 2), ("../outside.mp4", 2), ("https://example.invalid/video.mp4", 2),
                                      ("red clip.mp4", 2)] {
                let refusal = try await command.run(.ffmpeg, arguments: arguments(second: input, output: "media-results/rejected.mp4"))
                try require(refusal.exitCode == expected && refusal.outputPath == nil, "Unexpected validation result for \(input)")
            }
            let noOverwrite = try await command.run(.ffmpeg, arguments: arguments(output: path))
            try require(noOverwrite.exitCode == 1 && noOverwrite.stderr.contains("already exists"), "Concat overwrote output")
            try require(try await workspace.read(path) == joined, "Previously published output bytes changed")
            let cancelled = DSHFFmpegCancellation()
            cancelled.cancel()
            do {
                _ = try DSHFFmpegProcessor.concatMP4(required(originals["red clip.mp4"]),
                                                      following: required(originals["blue clip.mp4"]),
                                                      preserveAAC: true, cancellation: cancelled)
                throw Failure(check: "Native concat ignored cancellation")
            } catch let error as Failure { throw error }
            catch {}
            let files = try await workspace.list("media-results")
            try require(Set(files.map(\.name)) == ["joined.mp4", "video-only.mp4", "mpeg4.mp4"], "Refused concat had side effects")
            try await verifyApprovals(media)
            let approved = try await workspace.read("media-results/approved-concat.mp4")
            try approved.write(to: URL.documentsDirectory.appendingPathComponent("approved-concat.mp4"), options: .atomic)
            for (name, original) in originals {
                try require(try await workspace.read(name) == original, "An input was edited")
            }
            try writeReport(["passed": true, "orderedVideo": true, "alignedAAC": true, "videoOnly": true, "mpeg4StreamCopy": true,
                             "selectionAndTimingRejections": true, "atomicOutput": true,
                             "nativeCancellation": true, "deniedAndApproved": true])
            status = "FFmpeg concat passed"
        } catch {
            try? writeReport(["passed": false, "error": error.localizedDescription])
            status = "FFmpeg concat failed"
        }
    }

    private func arguments(first: String = "red clip.mp4", second: String = "blue clip.mp4",
                           output: String, audio: Bool = true) -> [String] {
        ["-concat", "-i", first, "-i", second, "-c", "copy"] + (audio ? [] : ["-an"]) + [output]
    }

    private func verifyOutput(_ processor: DSHMediaProcessor, data: Data, audio: Bool, codec: String = "h264") async throws {
        struct Container: Decodable { let streams: [Track] }
        struct Track: Decodable {
            let codec_name, codec_type, duration, start_time: String
            let width, height: Int?
        }
        let metadata = try await processor.commandProbe(data: data, streams: true, format: false, json: true)
        let tracks = try JSONDecoder().decode(Container.self, from: Data(metadata.utf8)).streams
        try require(tracks.count == (audio ? 2 : 1) && tracks.first?.codec_name == codec && tracks.first?.width == 96 &&
                    tracks.first?.height == 64 && (!audio || tracks.last?.codec_name == "aac"), "Wrong concat codecs or dimensions")
        for track in tracks {
            let elapsed = try required(Double(track.duration))
            let start = try required(Double(track.start_time))
            try require(abs(elapsed - 1.6) < 0.002 && abs(start) < 0.002, "Incorrect \(track.codec_type) timing")
        }
        let first = try await processor.run(.firstFrame, data: data)
        let later = try await processor.run(.transcodeMPEG4, data: data, audioMode: .videoOnly, videoFilter: nil,
                                             videoWindow: .init(startMilliseconds: 800, durationMilliseconds: 160))
        let second = try await processor.run(.firstFrame, data: later)
        let red = try pixel(first), blue = try pixel(second)
        try require(red[0] > 180 && red[2] < 70 && blue[0] < 70 && blue[2] > 160, "Clips appeared out of order")
        if audio {
            let wav = try await processor.extractWAV(data)
            try require(abs(try pitch(wav, start: 3200) - 440) < 25 && abs(try pitch(wav, start: 16000) - 660) < 25,
                        "Audio did not follow the requested clip order")
        }
    }

    @MainActor
    private func verifyApprovals(_ media: DSHMediaWorkspaceTool) async throws {
        let environment = ProcessInfo.processInfo.environment
        let port = try required(environment["DSH_CONCAT_ENGINE_PORT"].flatMap(Int.init))
        let token = try required(environment["DSH_CONCAT_ENGINE_TOKEN"])
        let model = try required(environment["DSH_CONCAT_MODEL_PORT"].flatMap(Int.init))
        let engineRoot = try required(environment["DSH_CONCAT_ENGINE_WORKSPACE"])
        let client = try DSHClient(port: port, token: token)
        let dispatcher = DSHHostToolDispatcher(tools: [media.commandTool])
        try await client.initialize(workspace: URL(fileURLWithPath: engineRoot, isDirectory: true),
                                    model: .init(provider: "openai-compatible", model: "ffmpeg-fixture",
                                                 baseURL: URL(string: "http://127.0.0.1:\(model)/v1"), apiKey: "fixture-key"),
                                    tools: dispatcher.tools)
        for allow in [false, true] {
            let session = try await client.createSession()
            let events = try await client.events()
            try await client.prompt("\(allow ? "approve" : "deny") ffmpeg concat", sessionID: session)
            var asked = false, invoked = false, finished = false, text = ""
            for try await event in events where event.sessionID == session {
                switch event.method {
                case "approval/request":
                    try require(!asked && event.params?["toolName"]?.string == "host_workspace_media_command",
                                "Wrong concat approval")
                    asked = true
                    try await client.approve(requestID: required(event.id), decision: allow ? .allowOnce : .reject)
                case "tool/execute":
                    try require(asked && allow && !invoked, "Concat executed before its approval")
                    invoked = dispatcher.handle(event, client: client)
                case "session.assistant-stream": text += event.params?["frame"]?["chunk"]?["text"]?.string ?? ""
                case "session.event" where event.params?["event"]?["type"]?.string == "turn/end": finished = true
                default: break
                }
                if finished { break }
            }
            let answer = allow ? "command output verified" : "command denial verified"
            try require(finished && asked && invoked == allow && text.contains(answer), "Incorrect DSH concat outcome")
        }
        let files = try await media.workspace.list("media-results")
        try require(!files.contains { $0.name == "denied-concat.mp4" }, "Denied concat published a file")
        try await verifyOutput(media.processor, data: media.workspace.read("media-results/approved-concat.mp4"), audio: true)
    }

    private func pixel(_ data: Data) throws -> [UInt8] {
        let image = try required(UIImage(data: data)?.cgImage?.cropping(to: CGRect(x: 10, y: 10, width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { storage in
            let context = try required(CGContext(data: storage.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                 bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return bytes
    }

    private func pitch(_ wav: Data, start: Int) throws -> Int {
        let length = 3200
        try require(wav.count >= 44 + (start + length) * 2, "Short concat audio")
        func sample(_ index: Int) -> Int16 {
            let offset = 44 + index * 2
            return Int16(bitPattern: UInt16(wav[offset]) | UInt16(wav[offset + 1]) << 8)
        }
        let rising = ((start + 1)..<(start + length)).count { sample($0 - 1) <= 0 && sample($0) > 0 }
        return rising * 16000 / length
    }

    private func required<Value>(_ value: Value?) throws -> Value {
        guard let value else { throw Failure(check: "Missing concat fixture data") }
        return value
    }

    private func require(_ condition: Bool, _ check: String) throws {
        guard condition else { throw Failure(check: check) }
    }

    private func writeReport(_ report: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            .write(to: URL.documentsDirectory.appendingPathComponent("report.json"), options: .atomic)
    }
}
