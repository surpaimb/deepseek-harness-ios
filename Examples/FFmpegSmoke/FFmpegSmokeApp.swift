import AVFoundation
import DSHRuntime
import DSHFFmpeg
import SwiftUI
import UIKit

@main
struct FFmpegSmokeApp: App {
    @State private var status = "Checking FFmpeg"

    var body: some Scene {
        WindowGroup {
            Text(status)
                .padding()
                .task { await run() }
        }
    }

    private struct VerifyError: Error { let check: String }

    private func require(_ condition: Bool, _ check: String) throws {
        guard condition else { throw VerifyError(check: check) }
    }

    @MainActor
    private func run() async {
        let environment = ProcessInfo.processInfo.environment
        let nonce = environment["DSH_FFMPEG_SMOKE_ID"].flatMap(UUID.init(uuidString:))
        do {
            guard let fixture = Bundle.main.url(forResource: "fixture", withExtension: "mp4", subdirectory: "MediaFixtures") else {
                throw VerifyError(check: "Media fixture path")
            }
            let bytes = try Data(contentsOf: fixture)
            let processor = DSHMediaProcessor()
            let metadata = try await processor.run(.probe, data: bytes)
            let json = try JSONSerialization.jsonObject(with: metadata) as? [String: Any]
            let tracks = json?["tracks"] as? [[String: Any]] ?? []
            try require(DSHFFmpegProcessor.ffmpegVersion == "9.1", "Pinned FFmpeg version")
            try require(DSHFFmpegProcessor.ffmpegLicense.contains("LGPL"), "LGPL build")
            try require(tracks.contains { $0["codec"] as? String == "h264" && $0["width"] as? Int == 1024 },
                        "Probe H.264")
            try require(tracks.contains { $0["codec"] as? String == "aac" && $0["sampleRate"] as? Int == 44100 },
                        "Probe AAC")
            let png = try await processor.run(.firstFrame, data: bytes)
            let image = UIImage(data: png)
            try require(image?.size == CGSize(width: 960, height: 540), "Decoded PNG dimensions")
            let wav = try await processor.run(.audio, data: bytes)
            try require(wav.starts(with: "RIFF".utf8) && wav.count > 32_000, "Decoded WAV payload")
            try require(Array(wav[22..<28]) == [1, 0, 128, 62, 0, 0], "Mono 16 kHz WAV header")
            do {
                _ = try await processor.run(.probe, data: Data("invalid".utf8))
                throw VerifyError(check: "Invalid input accepted")
            } catch let error as VerifyError { throw error }
            catch {}
            let cancellation = DSHFFmpegCancellation()
            cancellation.cancel()
            do {
                _ = try DSHFFmpegProcessor.transcodeVideoMP4(bytes, codec: .MPEG4, cancellation: cancellation)
                throw VerifyError(check: "Native cancellation did not stop media")
            } catch let error as VerifyError { throw error }
            catch {}
            var report: [String: Any] = [
                "passed": true,
                "ffmpeg": DSHFFmpegProcessor.ffmpegVersion,
                "license": DSHFFmpegProcessor.ffmpegLicense,
                "probe": true,
                "firstFramePNG": true,
                "audioWAV": true,
                "cancelled": true
            ]
            let mp4 = try await processor.run(.transcodeMPEG4, data: bytes)
            try await verifyMP4(mp4, codec: "mpeg4", processor: processor)
            report["mpeg4Video"] = true
            let h264 = try await verifyVideoToolbox(.transcodeH264, codec: "h264", bytes: bytes, processor: processor)
            report["h264Video"] = h264
            report["hevcVideo"] = try await verifyVideoToolbox(.transcodeHEVC, codec: "hevc", bytes: bytes, processor: processor)
            try await verifyDurationLimit(processor)
            report["videoDurationLimit"] = true
            let delayed = try mediaFixture("delayed-aac", withExtension: "mp4")
            let leading = try mediaFixture("leading-aac", withExtension: "mp4")
            let codec: DSHMediaProcessor.Operation = h264 == "passed" ? .transcodeH264 : .transcodeMPEG4
            let codecName = codec == .transcodeH264 ? "h264" : "mpeg4"
            let delayedOutput = try await processor.run(codec, data: delayed, preserveAAC: true)
            try await verifyMP4WithAAC(delayedOutput, source: delayed, codec: codecName, requestedOffset: 0.25, processor: processor)
            let leadingOutput = try await processor.run(.transcodeMPEG4, data: leading, preserveAAC: true)
            try await verifyMP4WithAAC(leadingOutput, source: leading, codec: "mpeg4", requestedOffset: -0.25, processor: processor)
            try await expectMissingAAC(mp4, processor: processor)
            try await expectMissingAAC(mediaFixture("non-aac", withExtension: "mov"), processor: processor)
            report["delayedAAC"] = true
            report["leadingAAC"] = true
            report["aacRequired"] = true
            report["h264AAC"] = h264
            let delayedPCM = try mediaFixture("delayed-pcm", withExtension: "mov")
            let leadingPCM = try mediaFixture("leading-pcm", withExtension: "mov")
            let encodedDelayed = try await processor.run(codec, data: delayedPCM, audioMode: .encodeAAC)
            try await verifyEncodedAAC(encodedDelayed, source: delayedPCM, codec: codecName, channels: 1,
                                       offset: 0.25, processor: processor)
            let encodedLeading = try await processor.run(.transcodeMPEG4, data: leadingPCM, audioMode: .encodeAAC)
            try await verifyEncodedAAC(encodedLeading, source: leadingPCM, codec: "mpeg4", channels: 2,
                                       offset: -0.25, processor: processor)
            try await verifyAACEncodingErrors(videoOnly: mp4, processor: processor)
            report["delayedPCM"] = true
            report["leadingPCM"] = true
            report["audioDurationLimit"] = true
            report["missingAudio"] = true
            if let nonce, let port = environment["DSH_FFMPEG_MODEL_PORT"].flatMap(Int.init) {
                try await verifyWorkspaceTool(bytes, aacFixture: delayed, pcmFixture: delayedPCM, runID: nonce, port: port,
                                              h264Available: h264 == "passed")
                report["approvedTool"] = true
                report["deniedTool"] = true
                report["selectedFilesOnly"] = true
                report["workspacePNG"] = true
                report["workspaceMP4"] = true
                report["workspaceAAC"] = true
                report["workspaceEncodedAAC"] = true
                report["upstreamProbeCommand"] = true
                report["ffmpegWorkspaceCommands"] = true
                report["ffmpegVideoPadding"] = true
                report["filterPixels"] = true
                report["filterMP4AAC"] = true
                report["filterRejections"] = true
                report["transposeOrientations"] = true
                report["transposeAspectAndAAC"] = true
                report["transposeRejections"] = true
                report["approvedCommand"] = true
                report["deniedCommand"] = true
                report["audioTrimAndGain"] = true
                report["audioEditRejections"] = true
                report["approvedAudioEdit"] = true
                report["deniedAudioEdit"] = true
                report["resampledWAV"] = true
                report["resampledWAVRejections"] = true
                report["approvedAudioTrack"] = true
                report["deniedAudioTrack"] = true
                report["videoWindow"] = true
                report["videoWindowRejections"] = true
                report["approvedVideoWindow"] = true
                report["deniedVideoWindow"] = true
                report["h264Window"] = h264
                report["videoFrameCadence"] = true
                report["videoFrameCadenceRejections"] = true
                report["approvedVideoFrameCadence"] = true
                report["deniedVideoFrameCadence"] = true
                report["h264FrameCadence"] = h264
            }
            if let nonce { try publish(report, nonce: nonce) }
            status = "FFmpeg verified"
        } catch {
            if let nonce { try? publish(["passed": false, "error": String(describing: error)], nonce: nonce) }
            status = "FFmpeg check failed"
        }
    }

    private func mediaFixture(_ name: String, withExtension filenameExtension: String) throws -> Data {
        guard let url = Bundle.main.url(forResource: name, withExtension: filenameExtension, subdirectory: "MediaFixtures") else {
            throw VerifyError(check: "Fixture \(name)")
        }
        return try Data(contentsOf: url)
    }

    private func verifyMP4WithAAC(
        _ output: Data, source: Data, codec: String, requestedOffset: Double, processor: DSHMediaProcessor
    ) async throws {
        func trackTimes(_ data: Data, expectedCodec: String) async throws -> (video: Double, audio: Double, audioDuration: Double) {
            let probe = try await processor.run(.probe, data: data)
            let metadata = try JSONSerialization.jsonObject(with: probe) as? [String: Any]
            let tracks = metadata?["tracks"] as? [[String: Any]] ?? []
            guard tracks.count == 2, let video = tracks.first(where: { $0["codec"] as? String == expectedCodec }),
                  let audio = tracks.first(where: { $0["codec"] as? String == "aac" && $0["sampleRate"] as? Int == 44100 }),
                  let videoStart = video["startSeconds"] as? Double, let audioStart = audio["startSeconds"] as? Double,
                  let audioDuration = audio["durationSeconds"] as? Double else {
                throw VerifyError(check: "Expected \(expectedCodec) video and AAC audio with timestamps")
            }
            return (videoStart, audioStart, audioDuration)
        }

        let original = try await trackTimes(source, expectedCodec: "h264")
        let copied = try await trackTimes(output, expectedCodec: codec)
        let inputOffset = original.audio - original.video
        let outputOffset = copied.audio - copied.video
        try require(abs(inputOffset - requestedOffset) < 0.04, "AAC fixture offset")
        try require(abs(inputOffset - outputOffset) < 0.025 && abs(original.audioDuration - copied.audioDuration) < 0.03,
                    "AAC \(requestedOffset) alignment and duration")
        let png = try await processor.run(.firstFrame, data: output)
        try require(UIImage(data: png)?.size == CGSize(width: 960, height: 540), "AAC MP4 video can be decoded")
    }

    private func expectMissingAAC(_ input: Data, processor: DSHMediaProcessor) async throws {
        do {
            _ = try await processor.run(.transcodeMPEG4, data: input, preserveAAC: true)
            throw VerifyError(check: "Expected a missing AAC track error")
        } catch let error as NSError where error.domain == "org.dshruntime.ffmpeg" &&
                                          error.localizedDescription.contains("does not contain an AAC audio track") {
            return
        }
    }

    private func verifyEncodedAAC(_ output: Data, source: Data, codec: String, channels: Int, offset: Double,
                                  processor: DSHMediaProcessor) async throws {
        func trackTimes(_ data: Data, videoCodec: String, audioCodec: String, rate: Int) async throws -> (Double, Double) {
            let probe = try await processor.run(.probe, data: data)
            let metadata = try JSONSerialization.jsonObject(with: probe) as? [String: Any]
            let tracks = metadata?["tracks"] as? [[String: Any]] ?? []
            guard tracks.count == 2, let video = tracks.first(where: { $0["codec"] as? String == videoCodec }),
                  let audio = tracks.first(where: { $0["codec"] as? String == audioCodec }),
                  audio["sampleRate"] as? Int == rate, audio["channels"] as? Int == channels,
                  let videoStart = video["startSeconds"] as? Double, let audioStart = audio["startSeconds"] as? Double,
                  let duration = audio["durationSeconds"] as? Double else {
                throw VerifyError(check: "Expected \(videoCodec)/\(audioCodec) at \(rate) Hz with timestamps")
            }
            return (audioStart - videoStart, duration)
        }

        let original = try await trackTimes(source, videoCodec: "h264", audioCodec: "pcm_s16le", rate: channels == 1 ? 32000 : 44100)
        let encoded = try await trackTimes(output, videoCodec: codec, audioCodec: "aac", rate: 48000)
        try require(abs(original.0 - offset) < 0.002, "PCM fixture audio offset")
        // AAC has a 1024-sample priming frame. MP4's reported start can include it for delayed tracks.
        try require(abs(encoded.0 - original.0) <= 0.024 && abs(encoded.0 + encoded.1 - original.0 - original.1) <= 0.003,
                    "Encoded AAC timeline for \(offset): \(original) → \(encoded)")
        let png = try await processor.run(.firstFrame, data: output)
        try require(UIImage(data: png)?.size == CGSize(width: 960, height: 540), "Encoded AAC MP4 video is decodable")
        let wav = try await processor.run(.audio, data: output)
        try require(wav.count > 14_044, "Encoded AAC audio is decodable")
        let samples = stride(from: 3244, to: 14044, by: 2).map { index in
            Int(Int16(bitPattern: UInt16(wav[index]) | (UInt16(wav[index + 1]) << 8)))
        }
        let periods = zip(samples, samples.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
        try require((171...182).contains(periods) && samples.contains(where: { $0 > 900 }), "AAC retains synthesized PCM signal")
    }

    private func verifyAACEncodingErrors(videoOnly: Data, processor: DSHMediaProcessor) async throws {
        do {
            _ = try await processor.run(.transcodeMPEG4, data: videoOnly, audioMode: .encodeAAC)
            throw VerifyError(check: "Expected a missing audio track error")
        } catch let error as NSError where error.domain == "org.dshruntime.ffmpeg" &&
                                          error.localizedDescription.contains("does not contain an audio track") {}
        do {
            let longAudio = try mediaFixture("long-audio", withExtension: "mov")
            _ = try await processor.run(.transcodeMPEG4, data: longAudio, audioMode: .encodeAAC)
            throw VerifyError(check: "Audio duration limit was not enforced")
        } catch let error as NSError where error.domain == "org.dshruntime.ffmpeg" && error.code == -Int(EFBIG) {}
    }

    private func verifyMP4(_ output: Data, codec: String, processor: DSHMediaProcessor) async throws {
        let probe = try await processor.run(.probe, data: output)
        let metadata = try JSONSerialization.jsonObject(with: probe) as? [String: Any]
        let tracks = metadata?["tracks"] as? [[String: Any]] ?? []
        let duration = metadata?["durationSeconds"] as? Double ?? 0
        try require(metadata?["format"] as? String == "mov,mp4,m4a,3gp,3g2,mj2" && tracks.count == 1 &&
                    tracks[0]["codec"] as? String == codec && (0.92...1.08).contains(duration), "MP4 \(codec) tracks and duration")
        let png = try await processor.run(.firstFrame, data: output)
        try require(UIImage(data: png)?.size == CGSize(width: 960, height: 540), "MP4 \(codec) decoded dimensions")
    }

    private func verifyVideoToolbox(
        _ operation: DSHMediaProcessor.Operation, codec: String, bytes: Data, processor: DSHMediaProcessor
    ) async throws -> String {
        let output: Data
        do {
            output = try await processor.run(operation, data: bytes)
        } catch let error as NSError where error.domain == "org.dshruntime.ffmpeg" && error.code == -542398533 {
            // FFmpeg's AVERROR_EXTERNAL indicates VideoToolbox declined the known-good profile.
            return "unavailable"
        }
        try await verifyMP4(output, codec: codec, processor: processor)
        return "passed"
    }

    private func verifyDurationLimit(_ processor: DSHMediaProcessor) async throws {
        guard let fixture = Bundle.main.url(forResource: "long-video", withExtension: "mp4", subdirectory: "MediaFixtures") else {
            throw VerifyError(check: "Long video fixture path")
        }
        do {
            _ = try await processor.run(.transcodeMPEG4, data: Data(contentsOf: fixture))
            throw VerifyError(check: "Video duration limit was not enforced")
        } catch let error as NSError where error.domain == "org.dshruntime.ffmpeg" && error.code == -Int(EFBIG) {
            return
        }
    }

    @MainActor
    private func verifyWorkspaceTool(_ bytes: Data, aacFixture: Data, pcmFixture: Data, runID: UUID, port: Int,
                                     h264Available: Bool) async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(runID.uuidString, isDirectory: true)
        let workspace = try DSHWorkspace(id: ".ffmpeg-\(runID.uuidString)")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: workspace.rootURL)
        }
        try await workspace.write(bytes, to: "fixture.mp4")
        try await workspace.write(aacFixture, to: "delayed-aac.mp4")
        try await workspace.write(mediaFixture("leading-aac", withExtension: "mp4"), to: "leading-aac.mp4")
        try await workspace.write(mediaFixture("long-video", withExtension: "mp4"), to: "long-video.mp4")
        try await workspace.write(pcmFixture, to: "delayed-pcm.mov")
        let runtime = DSHEmbeddedRuntime(
            engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
            dataDirectory: root.appendingPathComponent("Runtime", isDirectory: true),
            nodeEntry: { argc, argv in node_start(argc, argv) }
        )
        let pattern = try mediaFixture("filter-pattern", withExtension: "mp4")
        try await workspace.write(pattern, to: "filter-pattern.mp4")
        try await workspace.write(mediaFixture("audio-pattern", withExtension: "wav"), to: "audio-pattern.wav")
        try await workspace.write(mediaFixture("audio-long", withExtension: "wav"), to: "audio-long.wav")
        try await workspace.write(mediaFixture("audio-tracks", withExtension: "mov"), to: "audio-tracks.mov")
        // A real input that remains outside the host's approved selection.
        try await workspace.write(mediaFixture("audio-tracks", withExtension: "mov"), to: "unselected-tracks.mov")
        try await workspace.write(mediaFixture("video-window", withExtension: "mov"), to: "video-window.mov")
        let media = DSHMediaWorkspaceTool(workspace: workspace, selectedFiles: [
            "fixture.mp4", "delayed-aac.mp4", "delayed-pcm.mov", "filter-pattern.mp4", "audio-pattern.wav", "audio-long.wav", "video-window.mov",
            "audio-tracks.mov", "leading-aac.mp4", "long-video.mp4",
        ])
        let dispatcher = DSHHostToolDispatcher(tools: [media.tool, media.commandTool])
        let client = try await runtime.activateScope(.init(
            id: "ffmpeg-smoke",
            workspace: workspace.rootURL,
            model: .init(provider: "openai-compatible", model: "ffmpeg-fixture",
                         baseURL: URL(string: "http://127.0.0.1:\(port)/v1"), apiKey: "fixture-key"),
            tools: dispatcher.tools
        ))
        let events = try await client.events()
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "reject media", decision: .reject, answer: "media denial verified")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "approve media", decision: .allowOnce, answer: "media metadata verified")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "unselected media", decision: .allowOnce, answer: "media selection enforced")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "export media frame", decision: .allowOnce, answer: "media frame exported")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "transcode media video", decision: .allowOnce, answer: "media video transcoded")
        let outputs = try await workspace.list("media-results")
        guard outputs.count == 2, let frame = outputs.first(where: { $0.name.hasSuffix(".png") }),
              let video = outputs.first(where: { $0.name.hasSuffix(".mp4") }) else {
            throw VerifyError(check: "Expected converted PNG and MP4 workspace files")
        }
        let image = try await workspace.read("media-results/\(frame.name)")
        try require(UIImage(data: image)?.size == CGSize(width: 960, height: 540), "Workspace PNG can be decoded")
        let mp4 = try await workspace.read("media-results/\(video.name)")
        try await verifyMP4WithAAC(mp4, source: aacFixture, codec: "mpeg4", requestedOffset: 0.25,
                                   processor: DSHMediaProcessor())
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "encode media audio", decision: .allowOnce, answer: "media audio encoded")
        let outputsWithEncodedAudio = try await workspace.list("media-results")
        guard outputsWithEncodedAudio.count == 3, let encoded = outputsWithEncodedAudio.first(where: {
            $0.name.hasSuffix(".mp4") && $0.name != video.name
        }) else {
            throw VerifyError(check: "Expected encoded MP4 workspace file")
        }
        let encodedMP4 = try await workspace.read("media-results/\(encoded.name)")
        try await verifyEncodedAAC(encodedMP4, source: pcmFixture, codec: "mpeg4", channels: 1, offset: 0.25,
                                   processor: DSHMediaProcessor())
        try await verifyCommands(media, workspace: workspace)
        try await verifyFilters(media, workspace: workspace, source: pattern)
        try await verifyTranspose(media, workspace: workspace, source: pattern)
        try await FFmpegPadCheck.verify(media, source: pattern)
        try await verifyAudioEdits(media, workspace: workspace)
        let alternateAudio = try await verifyAudioTracks(media, workspace: workspace)
        try await verifyVideoWindows(media, workspace: workspace, h264Available: h264Available)
        try await verifyVideoFrameRates(media, workspace: workspace, h264Available: h264Available)
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "deny ffmpeg command", decision: .reject, answer: "command denial verified")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "approve ffprobe command", decision: .allowOnce, answer: "command probe verified")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "approve ffmpeg command", decision: .allowOnce, answer: "command output verified")
        let approvedOutput = try await workspace.read("media-results/approved-command.png")
        try require(UIImage(data: approvedOutput)?.size == CGSize(width: 160, height: 90), "Approved argv generated a filtered PNG")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "deny ffmpeg audio edit", decision: .reject, answer: "command denial verified")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "approve ffmpeg audio edit", decision: .allowOnce, answer: "command output verified")
        let approvedAudio = try monoSamples(await workspace.read("media-results/approved-edit.wav"))
        let originalAudio = try monoSamples(await workspace.read("media-results/command.wav"))
        try require(approvedAudio.count == 4_000 && zip(approvedAudio, originalAudio[2_000..<6_000]).allSatisfy {
            abs(2 * $0 - $1) <= 3
        }, "Approved DSH command trims and attenuates the selected AAC audio")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "deny ffmpeg audio track", decision: .reject, answer: "command denial verified")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "approve ffmpeg audio track", decision: .allowOnce, answer: "command output verified")
        let approvedTrack = try wavSamples(await workspace.read("media-results/approved-track.wav"), sampleRate: 44_100, channels: 2)
        try require(approvedTrack == Array(alternateAudio[2 * 5_072..<2 * 14_112]),
                    "Approved DSH command maps alternate audio and writes the expected stereo trim")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "deny ffmpeg video window", decision: .reject, answer: "command denial verified")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "approve ffmpeg video window", decision: .allowOnce, answer: "command output verified")
        let approvedVideo = try await workspace.read("media-results/approved-window.mp4")
        let timeline = try await videoAndAudioTimeline(approvedVideo, processor: media.processor)
        try require(abs(timeline.duration - 0.400) <= 0.002 && abs(timeline.offset - 0.200) <= 0.023,
                    "Approved DSH MP4 window preserves delayed audio: \(timeline)")
        let rotatedFrame = try await media.processor.run(.firstFrame, data: approvedVideo)
        try require(UIImage(data: rotatedFrame)?.size == CGSize(width: 40, height: 64), "Approved DSH MP4 window is rotated")
        try await FFmpegPadCheck.verifyApproval(client, dispatcher: dispatcher, media: media)
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "deny ffmpeg video cadence", decision: .reject, answer: "command denial verified")
        try await verifyDecision(client, events: events, dispatcher: dispatcher,
                                 prompt: "approve ffmpeg video cadence", decision: .allowOnce, answer: "command output verified")
        let cadencePath = "media-results/approved-cadence.mp4"
        try await checkSampleTimes(workspace.rootURL.appendingPathComponent(cadencePath), count: 10, start: 0, step: 1 / 25)
        let cadenceOutput = try await workspace.read(cadencePath)
        let cadenceTimeline = try await videoAndAudioTimeline(cadenceOutput, processor: media.processor)
        try require(abs(cadenceTimeline.duration - 0.400) <= 0.002 && abs(cadenceTimeline.offset - 0.200) <= 0.023,
                    "Approved FPS window preserves AAC start and exact duration: \(cadenceTimeline)")
        let approvedCadenceFrame = try await media.processor.run(.firstFrame, data: cadenceOutput)
        try require(UIImage(data: approvedCadenceFrame)?.size == CGSize(width: 40, height: 64), "Approved FPS composes with spatial filters")
        let artifacts = try await workspace.list("media-results")
        try require(!artifacts.contains { ["denied-command.png", "denied-edit.wav", "denied-track.wav", "denied-window.mp4", "denied-cadence.mp4"].contains($0.name) },
                    "Denied argv created no output")
        try await runtime.closeScope()
    }

    private func verifyVideoFrameRates(_ media: DSHMediaWorkspaceTool, workspace: DSHWorkspace, h264Available: Bool) async throws {
        let command = DSHMediaCommand(media: media)
        let input = ["-i", "filter-pattern.mp4"]
        let codecs = ["-c:v", "mpeg4", "-c:a", "copy"]
        let source = try await videoAndAudioTimeline(await workspace.read("filter-pattern.mp4"), processor: media.processor)
        for (rate, count, step) in [("6", 6, 1.0 / 6), ("30000/1001", 30, 1_001.0 / 30_000)] {
            let path = "media-results/rate-\(count).mp4"
            let result = try await command.run(.ffmpeg, arguments: input + ["-r", rate] + codecs + [path])
            try require(result.exitCode == 0, "Video rate \(rate): \(result.stderr)")
            try await checkSampleTimes(workspace.rootURL.appendingPathComponent(path), count: count, start: 0, step: step)
            let output = try await videoAndAudioTimeline(await workspace.read(path), processor: media.processor)
            try require(abs(output.duration - 1) <= 0.0002 && abs(output.offset - source.offset) <= 0.001,
                        "FPS \(rate) preserves full video duration and delayed AAC: \(output)")
        }
        let leading = "media-results/rate-leading.mp4"
        let leadingResult = try await command.run(.ffmpeg, arguments: ["-i", "leading-aac.mp4", "-r", "24"] + codecs + [leading])
        try require(leadingResult.exitCode == 0, "Video rate with leading audio: \(leadingResult.stderr)")
        let leadingSource = try await videoAndAudioTimeline(await workspace.read("leading-aac.mp4"), processor: media.processor, videoCodec: "h264")
        let leadingTimeline = try await videoAndAudioTimeline(await workspace.read(leading), processor: media.processor)
        try require(abs(leadingSource.offset + 0.25) <= 0.025 && abs(leadingTimeline.duration - leadingSource.duration) <= 0.002 &&
                    abs(leadingTimeline.offset - leadingSource.offset) <= 0.001,
                    "Fractional video start stays independent from leading audio: \(leadingTimeline)")
        // AVAssetReader can report track-relative timestamps for samples behind a leading edit list.
        try await checkSampleTimes(workspace.rootURL.appendingPathComponent(leading), count: 24, start: nil, step: 1 / 24)

        if h264Available {
            let path = "media-results/rate-h264.mp4"
            let result = try await command.run(.ffmpeg, arguments: input + ["-ss", "0.1", "-t", "0.241", "-r", "24", "-c:v", "h264_videotoolbox", "-an", path])
            try require(result.exitCode == 0, "VideoToolbox cadence: \(result.stderr)")
            try await checkSampleTimes(workspace.rootURL.appendingPathComponent(path), count: 6, start: 0, step: 1 / 24)
        }
        let rejected = "media-results/rate-rejected.mp4"
        for args in [input + ["-r", "0"], input + ["-r", "61"], input + ["-r", "59.94"], input + ["-r", "1/0"],
                     input + ["-r", "24", "-r", "30"], ["-r", "24"] + input] {
            let result = try await command.run(.ffmpeg, arguments: args + codecs + [rejected])
            try require(result.exitCode == 2 && result.outputPath == nil, "Rejected rate syntax \(args)")
        }
        let still = try await command.run(.ffmpeg, arguments: input + ["-r", "24", "-an", "-frames:v", "1", "media-results/rate-rejected.png"])
        let overlong = try await command.run(.ffmpeg, arguments: ["-i", "long-video.mp4", "-r", "1", "-c:v", "mpeg4", "-an", rejected])
        let names = try await workspace.list("media-results")
        try require(still.exitCode == 2 && overlong.exitCode == 1 && !names.contains { $0.name.hasPrefix("rate-rejected") },
                    "Rate selection preserves media type and duration bounds without publishing a partial output")
    }

    private func checkSampleTimes(_ file: URL, count: Int, start: Double?, step: Double) async throws {
        let asset = AVURLAsset(url: file)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VerifyError(check: "Missing video samples") }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        try require(reader.canAdd(output), "Read compressed video timestamps")
        reader.add(output)
        try require(reader.startReading(), "Start video timestamps: \(String(describing: reader.error))")
        var timestamps: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            let samples = CMSampleBufferGetNumSamples(sample)
            try require(samples <= 900 - timestamps.count, "Output cadence sample count bound")
            for index in 0..<samples {
                var timing = CMSampleTimingInfo()
                try require(CMSampleBufferGetSampleTimingInfo(sample, at: index, timingInfoOut: &timing) == noErr,
                            "Read presentation timestamp for compressed sample \(index)")
                timestamps.append(timing.presentationTimeStamp.seconds)
            }
        }
        let filename = file.lastPathComponent
        try require(reader.status == .completed && timestamps.count == count, "\(filename) expected \(count) frames, received \(timestamps.count): \(timestamps)")
        guard let origin = start ?? timestamps.first else { throw VerifyError(check: "Missing sample origin") }
        for (index, timestamp) in timestamps.enumerated() {
            let expected = origin + Double(index) * step
            try require(abs(timestamp - expected) <= 0.0001, "\(filename) frame \(index) PTS measured \(timestamp), expected \(expected)")
        }
    }

    private func verifyVideoWindows(_ media: DSHMediaWorkspaceTool, workspace: DSHWorkspace, h264Available: Bool) async throws {
        let command = DSHMediaCommand(media: media)
        let input = ["-i", "video-window.mov"]
        let filtered = ["-vf", "hflip,scale=48:32", "-c:v", "mpeg4"]
        let delayedArgs = ["-ss", "1.125", "-t", "0.650"] + filtered + ["-c:a", "aac", "media-results/window-delayed.mp4"]
        let delayed = try await command.run(.ffmpeg, arguments: input + delayedArgs)
        try require(delayed.exitCode == 0, "A/V video window: \(delayed.stderr)")
        let delayedOutput = try await workspace.read("media-results/window-delayed.mp4")
        let timeline = try await videoAndAudioTimeline(delayedOutput, processor: media.processor)
        try require(abs(timeline.duration - 0.650) <= 0.002 && abs(timeline.offset - 0.125) <= 0.023,
                    "Non-frame-aligned video trim with rebased delayed audio: \(timeline)")
        let firstFrame = try await media.processor.run(.firstFrame, data: delayedOutput)
        guard let picture = UIImage(data: firstFrame)?.cgImage, picture.width == 48, picture.height == 32 else {
            throw VerifyError(check: "Windowed and scaled frame dimensions")
        }
        let left = try pixel(picture, x: 4, y: 16)
        let right = try pixel(picture, x: 43, y: 16)
        try require(left[2] > 180 && left[0] < 80 && right[1] > 180 && right[2] < 80,
                    "Window decoded a middle frame and flipped blue/green regions")

        let interior = try await command.run(.ffmpeg, arguments: input + ["-ss", "2.035", "-t", "0.425", "-c:v", "mpeg4",
                                                                          "-c:a", "aac", "media-results/window-interior.mp4"])
        try require(interior.exitCode == 0, "Audio clip with cut inside PCM frames: \(interior.stderr)")
        let interiorOutput = try await workspace.read("media-results/window-interior.mp4")
        let interiorTimeline = try await videoAndAudioTimeline(interiorOutput, processor: media.processor)
        try require(abs(interiorTimeline.duration - 0.425) <= 0.002 && abs(interiorTimeline.offset) <= 0.023,
                    "A/V tracks align in the interior window: \(interiorTimeline)")
        let wav = try monoSamples(await media.processor.run(.audio, data: interiorOutput))
        try require(wav.count >= 5_500 && wav.count <= 7_160, "Trimmed AAC has bounded sample output")
        let pcm = wav[1_600..<4_160]
        let crossings = zip(pcm, pcm.dropFirst()).filter { $0 <= 0 && $1 > 0 }.count
        try require((103...108).contains(crossings) && pcm.contains { $0 > 2_000 }, "Interior window re-encodes the correct tone")

        let encoders = h264Available ? ["mpeg4", "h264_videotoolbox"] : ["mpeg4"]
        for encoder in encoders {
            let output = "media-results/window-eof-\(encoder).mp4"
            let silent = try await command.run(.ffmpeg, arguments: input + ["-ss", "2.925", "-t", "0.500", "-c:v", encoder,
                                                                            "-an", output])
            try require(silent.exitCode == 0, "Video-only partial window at EOF with \(encoder): \(silent.stderr)")
            let eof = try await media.processor.run(.probe, data: workspace.read(output))
            let metadata = try JSONSerialization.jsonObject(with: eof) as? [String: Any]
            let tracks = metadata?["tracks"] as? [[String: Any]] ?? []
            let duration = tracks.first?["durationSeconds"] as? Double ?? 0
            try require(tracks.count == 1 && abs(duration - 0.075) <= 0.002,
                        "\(encoder) video-only window respects actual source EOF: \(duration)")
        }

        let blocked: [([String], Int)] = [
            (["-ss", "0.1", "-an"], 2), (["-t", "0", "-an"], 2), (["-t", "15.001", "-an"], 2),
            (["-ss", "301", "-t", "1", "-an"], 2), (["-t", "0.2", "-c:a", "copy"], 2),
            (["-ss", "4", "-t", "0.2", "-an"], 1), (["-t", "0.2", "-c:a", "aac"], 1),
        ]
        let reject = "media-results/window-rejected.mp4"
        for (arguments, code) in blocked {
            let result = try await command.run(.ffmpeg, arguments: input + arguments + ["-c:v", "mpeg4", reject])
            try require(result.exitCode == code && result.outputPath == nil, "Rejected video window \(arguments): \(result.stderr)")
        }
        let unselected = try await command.run(.ffmpeg, arguments: ["-i", "unselected.mov", "-t", "1", "-an", "-c:v", "mpeg4", reject])
        let duplicate = try await command.run(.ffmpeg, arguments: input + delayedArgs)
        let unchanged = try await workspace.read("media-results/window-delayed.mp4")
        let entries = try await workspace.list("media-results")
        try require(unselected.exitCode == 2 && duplicate.stderr.contains("already exists") && unchanged == delayedOutput &&
                    !entries.contains { $0.name == "window-rejected.mp4" }, "Clip failure preserves file selection and output protection")
        let cancelled = DSHFFmpegCancellation()
        cancelled.cancel()
        do {
            _ = try DSHFFmpegProcessor.transcodeVideoMP4(try mediaFixture("video-window", withExtension: "mov"), codec: .MPEG4,
                audioMode: .encodeAAC, videoFilter: nil, startMilliseconds: 250, durationMilliseconds: 500, cancellation: cancelled)
            throw VerifyError(check: "Cancelled video window produced output")
        } catch let error as VerifyError { throw error }
        catch {}
    }

    private func verifyAudioEdits(_ media: DSHMediaWorkspaceTool, workspace: DSHWorkspace) async throws {
        let command = DSHMediaCommand(media: media)
        let format = ["-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le"]
        let input = ["-i", "audio-pattern.wav"]

        func render(_ input: [String], _ options: [String], as name: String) async throws -> [Int] {
            let output = "media-results/\(name).wav"
            let result = try await command.run(.ffmpeg, arguments: input + options + format + [output])
            try require(result.exitCode == 0 && result.outputPath == output, "Edited WAV \(name): \(result.stderr)")
            return try monoSamples(await workspace.read(output))
        }

        let original = try await render(input, [], as: "audio-original")
        try require(original.count == 16_000, "Unedited output preserves one second at 16 kHz")
        let boosted = try await render(input, ["-ss", "0.310", "-t", "0.225", "-af", "volume=+6.020dB"], as: "audio-boosted")
        try require(boosted.count == 3_600 && zip(boosted, original[4_960..<8_560]).allSatisfy {
            abs($0 - 2 * $1) <= 4
        }, "Sample-accurate clip and dB gain")
        let muted = try await render(input, ["-t", "0.023", "-af", "volume=0"], as: "audio-muted")
        try require(muted.count == 368 && muted.allSatisfy { $0 == 0 }, "Explicit zero gain mutes without changing the sample count")
        let clipped = try await render(input, ["-ss", "0.800", "-t", "1", "-af", "volume=4"], as: "audio-clipped")
        try require(clipped.count == 3_200 && clipped.min() == -32_768 && clipped.max() == 32_767,
                    "Clips correctly at EOF and saturates boosted PCM")

        let long = ["-i", "audio-long.wav"]
        let late = try await render(long, ["-ss", "62.125", "-t", "0.250"], as: "audio-late")
        try require(late.count == 4_000 && late.contains { $0 > 1_000 }, "Streaming trim can reach audio beyond the 60 second output limit")

        let rejected = "media-results/rejected-audio.wav"
        for options in [["-ss", "-1"], ["-ss", "301"], ["-t", "0"], ["-t", "60.001"], ["-t", "0.0001"],
                        ["-af", "amovie=https://fixture/audio.wav"], ["-af", "volume=1+1"], ["-af", "volume=-61dB"],
                        ["-af", "volume=1,volume=2"], ["-af", "volume=4.1"], ["-t", "1", "-t", "2"]] {
            let result = try await command.run(.ffmpeg, arguments: input + options + format + [rejected])
            try require(result.exitCode == 2 && result.outputPath == nil, "Rejected unsupported audio edit \(options)")
        }
        let unbounded = try await command.run(.ffmpeg, arguments: long + format + [rejected])
        let empty = try await command.run(.ffmpeg, arguments: input + ["-ss", "5", "-t", "1"] + format + [rejected])
        let unselected = try await command.run(.ffmpeg, arguments: ["-i", "unselected.mp4", "-t", "1"] + format + [rejected])
        let duplicate = try await command.run(.ffmpeg, arguments: input + ["-t", "1"] + format + ["media-results/audio-muted.wav"])
        try require(unbounded.exitCode == 1 && empty.exitCode == 1 && unselected.exitCode == 2 && duplicate.stderr.contains("already exists"),
                    "Audio edit preserves output length, selection and no-overwrite protections")
        let unchanged = try monoSamples(await workspace.read("media-results/audio-muted.wav"))
        let entries = try await workspace.list("media-results")
        try require(unchanged == muted && !entries.contains { $0.name == "rejected-audio.wav" }, "Failed edits write no audio")
    }

    private func verifyAudioTracks(_ media: DSHMediaWorkspaceTool, workspace: DSHWorkspace) async throws -> [Int] {
        let command = DSHMediaCommand(media: media)
        let input = ["-i", "audio-tracks.mov"]
        let stereo = ["-vn", "-ac", "2", "-ar", "44100", "-c:a", "pcm_s16le"]
        let alternate = try await command.run(.ffmpeg, arguments: input + ["-map", "0:a:1"] + stereo + ["media-results/alternate.wav"])
        try require(alternate.exitCode == 0, "Alternate audio export: \(alternate.stderr)")
        let source = try await workspace.read("audio-tracks.mov")
        let wave = try await workspace.read("media-results/alternate.wav")
        let samples = try wavSamples(wave, sampleRate: 44_100, channels: 2)
        try require(samples.count == 44_100 * 2, "Complete 48 kHz input is resampled to one second of stereo at 44.1 kHz")
        for (channel, expected) in [(0, 440), (1, 880)] {
            let risingCrossings = stride(from: channel, to: samples.count - 2, by: 2).count { samples[$0] <= 0 && samples[$0 + 2] > 0 }
            try require(abs(risingCrossings - expected) <= 2, "Separate channel \(channel) preserves its \(expected) Hz tone")
        }
        let primary = try await media.processor.extractWAV(source, options: .init(audioTrack: 0, sampleRate: 48_000, channels: 2))
        let primarySamples = try wavSamples(primary, sampleRate: 48_000, channels: 2)
        let primaryCrossings = stride(from: 0, to: primarySamples.count - 2, by: 2).count { primarySamples[$0] <= 0 && primarySamples[$0 + 2] > 0 }
        try require(primarySamples.count == 48_000 * 2 && abs(primaryCrossings - 220) <= 2 &&
                    stride(from: 0, to: primarySamples.count, by: 2).allSatisfy { primarySamples[$0] == primarySamples[$0 + 1] },
                    "Swift API selects the first mono track, then maps it to both stereo channels")

        let trimOptions = ["-map", "0:a:1", "-ss", "0.115", "-t", "0.205"]
        let trimmed = try await command.run(.ffmpeg, arguments: input + trimOptions + ["-af", "volume=0.5"] + stereo + ["media-results/alternate-trim.wav"])
        try require(trimmed.exitCode == 0, "Trimmed stereo export: \(trimmed.stderr)")
        let trimmedSamples = try wavSamples(await workspace.read("media-results/alternate-trim.wav"), sampleRate: 44_100, channels: 2)
        try require(trimmedSamples.count == 9_040 * 2 && zip(trimmedSamples, samples[2 * 5_072..<2 * 14_112]).allSatisfy {
            abs(2 * $0 - $1) <= 3
        }, "44.1 kHz trim rounds both time boundaries and applies gain independently to stereo samples")
        let muted = try await media.processor.extractWAV(source, options: .init(audioTrack: 1, sampleRate: 44_100, channels: 2,
                                                                               durationMilliseconds: 3, volume: 0))
        let mutedSamples = try wavSamples(muted, sampleRate: 44_100, channels: 2)
        try require(mutedSamples.count == 132 * 2 && mutedSamples.allSatisfy { $0 == 0 }, "Stereo zero gain mutes both channels")

        let rejected = "media-results/rejected-track.wav"
        let pcm = ["-vn", "-c:a", "pcm_s16le"]
        for extra in [["-map", "1:a:0"], ["-map", "0:v:0"], ["-map", "0:a:1?"], ["-map", "0:a:32"],
                      ["-map", "0:a:0", "-map", "0:a:1"]] {
            let result = try await command.run(.ffmpeg, arguments: input + extra + stereo + [rejected])
            try require(result.exitCode == 2 && result.outputPath == nil, "Unsupported audio map \(extra)")
        }
        for format in [["-ac", "3", "-ar", "44100"], ["-ac", "2", "-ar", "7999"], ["-ac", "2", "-ar", "48001"]] {
            let result = try await command.run(.ffmpeg, arguments: input + format + pcm + [rejected])
            try require(result.exitCode == 2 && result.outputPath == nil, "Unsupported audio format \(format)")
        }
        let missing = try await command.run(.ffmpeg, arguments: input + ["-map", "0:a:2"] + stereo + [rejected])
        let unselected = try await command.run(.ffmpeg, arguments: ["-i", "unselected-tracks.mov", "-map", "0:a:1"] + stereo + [rejected])
        let tooLong = try await command.run(.ffmpeg, arguments: ["-i", "audio-long.wav"] + stereo + [rejected])
        try require(missing.exitCode == 1 && unselected.exitCode == 2 && tooLong.exitCode == 1,
                    "Missing, unselected, and overlong audio exit codes: \(missing.exitCode), \(unselected.exitCode), \(tooLong.exitCode)")
        do {
            _ = try await media.processor.extractWAV(source, options: .init(audioTrack: 2))
            throw VerifyError(check: "Swift API unexpectedly exported a missing track")
        } catch let error as NSError where error.domain == "org.dshruntime.ffmpeg" {
            try require(error.localizedDescription == "Stream not found", "Swift API reports a missing track")
        }
        let outputs = try await workspace.list("media-results")
        try require(!outputs.contains { $0.name == "rejected-track.wav" }, "Failed audio exports create no file")
        return samples
    }

    private func monoSamples(_ wave: Data) throws -> [Int] {
        try wavSamples(wave, sampleRate: 16_000, channels: 1)
    }

    private func wavSamples(_ wave: Data, sampleRate: Int, channels: Int) throws -> [Int] {
        func littleEndian(_ offset: Int, count: Int) -> Int {
            (0..<count).reduce(0) { $0 | (Int(wave[offset + $1]) << (8 * $1)) }
        }
        let frameSize = channels * 2
        try require(wave.count >= 44 && (wave.count - 44).isMultiple(of: frameSize) && wave.starts(with: "RIFF".utf8) &&
                    wave[8..<16].elementsEqual("WAVEfmt ".utf8) && wave[36..<40].elementsEqual("data".utf8) &&
                    littleEndian(4, count: 4) == wave.count - 8 && littleEndian(40, count: 4) == wave.count - 44 &&
                    littleEndian(20, count: 2) == 1 && littleEndian(22, count: 2) == channels && littleEndian(34, count: 2) == 16 &&
                    littleEndian(24, count: 4) == sampleRate && littleEndian(28, count: 4) == sampleRate * frameSize &&
                    littleEndian(32, count: 2) == frameSize, "Expected \(sampleRate) Hz, \(channels)-channel WAV PCM")
        return stride(from: 44, to: wave.count, by: 2).map {
            Int(Int16(bitPattern: UInt16(wave[$0]) | (UInt16(wave[$0 + 1]) << 8)))
        }
    }

    private func verifyCommands(_ media: DSHMediaWorkspaceTool, workspace: DSHWorkspace) async throws {
        let command = DSHMediaCommand(media: media)
        let version = try await command.run(.ffmpeg, arguments: ["-version"])
        try require(version.stdout == "ffmpeg version 9.1\n", "Real compiled version via argv")
        let probe = try await command.run(.ffprobe, arguments: ["-v", "error", "-show_streams", "-show_format", "-of", "json", "fixture.mp4"])
        let result = try JSONSerialization.jsonObject(with: Data(probe.stdout.utf8)) as? [String: Any]
        let tracks = result?["streams"] as? [[String: Any]] ?? []
        let format = result?["format"] as? [String: Any]
        try require(probe.exitCode == 0 && format?["filename"] as? String == "workspace-input" &&
                    tracks.contains { $0["codec_name"] as? String == "h264" && $0["width"] as? Int == 1024 } &&
                    !probe.stdout.contains(workspace.rootURL.path), "Upstream JSON writer returns anonymous real media metadata")
        let text = try await command.run(.ffprobe, arguments: ["-show_format", "fixture.mp4"])
        try require(text.exitCode == 0 && text.stdout.contains("[FORMAT]") && !text.stdout.contains("[STREAM]"),
                    "Upstream text writer resets sections between invocations")
        let selected = try await command.run(.ffprobe, arguments: ["-of", "json", "-select_streams", "a:0", "-show_entries",
                                                                  "stream=codec_name,sample_rate", "fixture.mp4"])
        let selection = try JSONSerialization.jsonObject(with: Data(selected.stdout.utf8)) as? [String: Any]
        let selectedTracks = selection?["streams"] as? [[String: String]]
        try require(selected.exitCode == 0 && selectedTracks == [["codec_name": "aac", "sample_rate": "44100"]],
                    "Command stream and field selection")
        let blocked = [
            ["-show_format", "https://host/audio.wav"], ["-show_format", "../fixture.mp4"],
            ["-show_streams", "-o", "media-results/leak.json", "fixture.mp4"],
            ["-show_format", "unselected.mp4"], ["-/show_entries", "format.txt", "fixture.mp4"],
        ]
        for arguments in blocked {
            let rejected = try await command.run(.ffprobe, arguments: arguments)
            try require(rejected.exitCode != 0 && rejected.stdout.isEmpty, "Argv rejects an unsafe or unselected source")
        }
        let waveArgs = ["-n", "-nostdin", "-i", "fixture.mp4", "-vn", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le",
                        "media-results/command.wav"]
        let audio = try await command.run(.ffmpeg, arguments: waveArgs)
        let wave = try await workspace.read("media-results/command.wav")
        try require(audio.exitCode == 0 && wave.starts(with: "RIFF".utf8), "Real WAV output via ffmpeg argv")
        let duplicate = try await command.run(.ffmpeg, arguments: waveArgs)
        let unchanged = try await workspace.read("media-results/command.wav")
        try require(duplicate.exitCode != 0 && duplicate.stderr.contains("already exists") &&
                    unchanged == wave, "Argv cannot overwrite a workspace file")
        let converted = try await command.run(.ffmpeg, arguments: ["-i", "fixture.mp4", "-c:v", "mpeg4", "-an", "media-results/command.mp4"])
        try require(converted.exitCode == 0, "Real MP4 output via ffmpeg argv")
        let mp4 = try await workspace.read("media-results/command.mp4")
        try await verifyMP4(mp4, codec: "mpeg4", processor: DSHMediaProcessor())
        let badOutput = try await command.run(.ffmpeg, arguments: ["-i", "fixture.mp4", "-frames:v", "1", "-an", "../../frame.png"])
        try require(badOutput.exitCode != 0, "Argv rejects output traversal")
    }

    private func verifyFilters(_ media: DSHMediaWorkspaceTool, workspace: DSHWorkspace, source: Data) async throws {
        let command = DSHMediaCommand(media: media)
        let input = ["-i", "filter-pattern.mp4"]
        let filter = "crop=96:64:8:6,hflip,vflip,scale=48:32"
        let png = try await command.run(.ffmpeg, arguments: input + ["-vf", filter, "-an", "-frames:v", "1", "media-results/filtered.png"])
        try require(png.exitCode == 0, "Filter PNG command: \(png.stderr)")
        try checkFilterPixels(await workspace.read("media-results/filtered.png"))

        let video = try await command.run(.ffmpeg, arguments: input + ["-vf", filter, "-c:v", "mpeg4", "-c:a", "copy", "media-results/filtered.mp4"])
        try require(video.exitCode == 0, "Filter MP4 command: \(video.stderr)")
        let output = try await workspace.read("media-results/filtered.mp4")
        let processor = DSHMediaProcessor()
        try checkFilterPixels(await processor.run(.firstFrame, data: output))
        let original = try await videoAndAudioTimeline(source, processor: processor)
        let filtered = try await videoAndAudioTimeline(output, processor: processor)
        try require(abs(original.offset - 0.25) <= 0.025 && abs(filtered.offset - original.offset) <= 0.002 &&
                    abs(filtered.duration - original.duration) <= 0.002, "Filter preserves video timeline and delayed AAC")

        let outputPath = "media-results/rejected-filter.png"
        for (pattern, code) in [("movie=https://fixture/extra.mp4", 2), ("movie=fixture.mp4", 2),
                                ("scale=iw/2:20", 2), ("scale=961:960", 2), ("crop=20:20:-1:0", 2),
                                ("hflip, vflip", 2), ("hflip,vflip,hflip,vflip,hflip", 2), ("crop=20:20:120:0", 1),
                                ("scale=16:16,crop=12:12:5:0", 1)] {
            let result = try await command.run(.ffmpeg, arguments: input + ["-vf", pattern, "-an", "-frames:v", "1", outputPath])
            try require(result.exitCode == code && result.outputPath == nil, "Filter rejection for \(pattern)")
        }
        let wave = try await command.run(.ffmpeg, arguments: input + ["-vf", "hflip", "-vn", "-ac", "1", "-ar", "16000",
                                                                     "-c:a", "pcm_s16le", "media-results/rejected-filter.wav"])
        try require(wave.exitCode == 2, "WAV cannot accept video filters")
        let unselected = try await command.run(.ffmpeg, arguments: ["-i", "unselected.mp4", "-vf", "hflip", "-an", "-frames:v", "1", outputPath])
        try require(unselected.exitCode == 2 && unselected.stderr.contains("Select"), "Filters require a selected source")
        let artifacts = try await workspace.list("media-results")
        try require(!artifacts.contains { $0.name.hasPrefix("rejected-filter") }, "Rejected filters must not write output")
    }

    private func verifyTranspose(_ media: DSHMediaWorkspaceTool, workspace: DSHWorkspace, source: Data) async throws {
        let command = DSHMediaCommand(media: media)
        let input = ["-i", "filter-pattern.mp4"]
        let pngArguments = ["-an", "-frames:v", "1"]
        let corners = [(8, 8), (72, 8), (8, 120), (72, 120)]
        let directions = ["cclock_flip", "clock", "cclock", "clock_flip"]
        for (redCorner, direction) in directions.enumerated() {
            for value in [direction, String(redCorner)] {
                let path = "media-results/transpose-\(value).png"
                let result = try await command.run(.ffmpeg, arguments: input + ["-vf", "transpose=\(value)"] + pngArguments + [path])
                try require(result.exitCode == 0, "Transpose \(value) PNG: \(result.stderr)")
                let data = try await workspace.read(path)
                guard let image = UIImage(data: data)?.cgImage, image.width == 80, image.height == 128 else {
                    throw VerifyError(check: "Transpose \(value) swaps frame dimensions")
                }
                for (corner, position) in corners.enumerated() {
                    let bytes = try pixel(image, x: position.0, y: position.1)
                    let red = corner == redCorner
                    try require(red ? bytes[0] > 180 && bytes[2] < 80 : bytes[0] < 80 && bytes[2] > 180,
                                "Transpose \(value) output color at \(position)")
                }
            }
        }

        let path = "media-results/transpose-video.mp4"
        let video = try await command.run(.ffmpeg, arguments: input + ["-vf", "transpose=clock", "-c:v", "mpeg4", "-c:a", "copy", path])
        try require(video.exitCode == 0, "Transpose MP4 with AAC: \(video.stderr)")
        let output = try await workspace.read(path)
        let probe = try await media.processor.commandProbe(data: output, streams: true, format: false, json: true)
        let metadata = try JSONSerialization.jsonObject(with: Data(probe.utf8)) as? [String: Any]
        let stream = (metadata?["streams"] as? [[String: Any]])?.first { $0["codec_type"] as? String == "video" }
        try require(stream?["width"] as? Int == 80 && stream?["height"] as? Int == 128 &&
                    stream?["sample_aspect_ratio"] as? String == "1:2", "Transpose MP4 inverts 2:1 SAR: \(probe)")
        let original = try await videoAndAudioTimeline(source, processor: media.processor)
        let rotated = try await videoAndAudioTimeline(output, processor: media.processor)
        try require(abs(rotated.offset - original.offset) <= 0.002 && abs(rotated.duration - original.duration) <= 0.002,
                    "Transpose MP4 preserves AAC delay and duration: \(rotated)")

        let chainedPath = "media-results/transpose-chain.png"
        let chain = ["-vf", "transpose=clock,crop=64:96:4:0,scale=32:48"]
        let chained = try await command.run(.ffmpeg, arguments: input + chain + pngArguments + [chainedPath])
        try require(chained.exitCode == 0, "Transpose/crop/scale PNG: \(chained.stderr)")
        let chainedFrame = try await workspace.read(chainedPath)
        try require(UIImage(data: chainedFrame)?.size == CGSize(width: 32, height: 48), "Crop and scale receive rotated dimensions")

        let rejectedPath = "media-results/transpose-rejected.png"
        for (filter, code) in [("transpose=90", 2), ("transpose=4", 2), ("transpose=", 2),
                               ("transpose=clock:passthrough=portrait", 2), ("transpose=clock,crop=100:64:0:0", 1)] {
            let result = try await command.run(.ffmpeg, arguments: input + ["-vf", filter] + pngArguments + [rejectedPath])
            try require(result.exitCode == code && result.outputPath == nil, "Transpose rejection for \(filter)")
        }
        let artifacts = try await workspace.list("media-results")
        try require(!artifacts.contains { $0.name == "transpose-rejected.png" }, "Rejected transpose creates no output")
    }

    private func videoAndAudioTimeline(_ data: Data, processor: DSHMediaProcessor, videoCodec: String = "mpeg4") async throws -> (offset: Double, duration: Double) {
        let probe = try await processor.run(.probe, data: data)
        let metadata = try JSONSerialization.jsonObject(with: probe) as? [String: Any]
        let tracks = metadata?["tracks"] as? [[String: Any]] ?? []
        guard let video = tracks.first(where: { $0["codec"] as? String == videoCodec }),
              let audio = tracks.first(where: { $0["codec"] as? String == "aac" }),
              let videoStart = video["startSeconds"] as? Double, let audioStart = audio["startSeconds"] as? Double,
              let duration = video["durationSeconds"] as? Double else {
            throw VerifyError(check: "Filter MPEG-4 and AAC track timestamps")
        }
        return (audioStart - videoStart, duration)
    }

    private func checkFilterPixels(_ png: Data) throws {
        guard let image = UIImage(data: png)?.cgImage, image.width == 48, image.height == 32 else {
            throw VerifyError(check: "Filter output dimensions")
        }
        for (x, y, red) in [(4, 3, false), (43, 3, false), (4, 28, false), (43, 28, true)] {
            let bytes = try pixel(image, x: x, y: y)
            try require(red ? bytes[0] > 180 && bytes[2] < 80 : bytes[0] < 80 && bytes[2] > 180,
                        "Filter transformed pixel at \(x), \(y)")
        }
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        guard let point = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            throw VerifyError(check: "Filter sample position")
        }
        var bytes = [UInt8](repeating: 0, count: 4)
        let rendered = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(point, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        try require(rendered, "Filter sample rendering")
        return bytes
    }

    @MainActor
    private func verifyDecision(
        _ client: DSHClient, events: AsyncThrowingStream<DSHMessage, Error>, dispatcher: DSHHostToolDispatcher,
        prompt: String, decision: DSHApproval, answer: String
    ) async throws {
        let session = try await client.createSession()
        try await client.prompt(prompt, sessionID: session)
        var approvedOnce = false
        var invoked = false
        var response = ""
        for try await event in events where event.sessionID == session {
            if event.method == "approval/request", let id = event.id {
                try require(!approvedOnce, "Duplicate media approval")
                approvedOnce = true
                try await client.approve(requestID: id, decision: decision)
            } else if event.method == "tool/execute" {
                try require(approvedOnce && decision == .allowOnce, "Media tool executed before approval")
                invoked = dispatcher.handle(event, client: client)
            } else if event.method == "session.assistant-stream",
                      let text = event.params?["frame"]?["chunk"]?["text"]?.string {
                response += text
            } else if event.method == "session.event", event.params?["event"]?["type"]?.string == "turn/end" {
                try require(approvedOnce && invoked == (decision == .allowOnce) && response.contains(answer),
                            "Unexpected media outcome from fixture model")
                return
            }
        }
        throw VerifyError(check: "Media session did not finish")
    }

    private func publish(_ report: [String: Any], nonce: UUID) throws {
        let url = URL.documentsDirectory.appendingPathComponent("ffmpeg-\(nonce.uuidString).json")
        try JSONSerialization.data(withJSONObject: report, options: .sortedKeys).write(to: url, options: .atomic)
    }
}
