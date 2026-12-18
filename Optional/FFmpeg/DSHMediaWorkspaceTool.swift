import DSHRuntime
@preconcurrency import DSHFFmpeg
import Foundation

public actor DSHMediaProcessor {
    public struct WAVOptions: Sendable {
        let audioTrack: Int?
        let sampleRate: Int
        let channels: Int
        let startMilliseconds: Int
        let durationMilliseconds: Int
        let volume: Double

        /// Select an optional zero-based audio track, mono or stereo, and an integer rate from 8–48 kHz.
        /// A duration of zero reads through EOF, subject to the 60-second limit.
        public init(audioTrack: Int? = nil, sampleRate: Int = 16_000, channels: Int = 1,
                    startMilliseconds: Int = 0, durationMilliseconds: Int = 0, volume: Double = 1) {
            self.audioTrack = audioTrack
            self.sampleRate = sampleRate
            self.channels = channels
            self.startMilliseconds = startMilliseconds
            self.durationMilliseconds = durationMilliseconds
            self.volume = volume
        }
    }

    struct VideoWindow: Sendable {
        let startMilliseconds: Int
        let durationMilliseconds: Int
    }

    public enum Operation: String, CaseIterable, Sendable {
        case probe, firstFrame, audio, transcodeMPEG4, transcodeH264, transcodeHEVC

        fileprivate var outputExtension: String? {
            switch self {
            case .probe: return nil
            case .firstFrame: return "png"
            case .audio: return "wav"
            case .transcodeMPEG4, .transcodeH264, .transcodeHEVC: return "mp4"
            }
        }
    }
    public enum MediaError: Error { case busy, invalidAudioOption }

    public enum AudioMode: String, CaseIterable, Sendable {
        case videoOnly, copyAAC, encodeAAC

        fileprivate var native: DSHFFmpegAudioMode {
            switch self {
            case .videoOnly: return .videoOnly
            case .copyAAC: return .copyAAC
            case .encodeAAC: return .encodeAAC
            }
        }
    }

    private struct Cancellation: @unchecked Sendable {
        // The framework's cancellation flag is atomic and has no other mutable state.
        let token = DSHFFmpegCancellation()
    }

    private var busy = false

    public init() {}

    public func run(_ operation: Operation, data: Data, preserveAAC: Bool = false) async throws -> Data {
        try await run(operation, data: data, audioMode: preserveAAC ? .copyAAC : .videoOnly)
    }

    public func run(_ operation: Operation, data: Data, audioMode: AudioMode) async throws -> Data {
        try await run(operation, data: data, audioMode: audioMode, videoFilter: nil)
    }

    public func extractWAV(_ data: Data, options: WAVOptions = .init()) async throws -> Data {
        try await run(.audio, data: data, audioMode: .videoOnly, videoFilter: nil, wav: options)
    }

    /// Exports the first frame at or after the given millisecond position on the input timeline.
    public func extractPNGFrame(_ data: Data, atMilliseconds position: Int = 0,
                                videoFilter: String? = nil) async throws -> Data {
        try await run(.firstFrame, data: data, audioMode: .videoOnly, videoFilter: videoFilter, pngStartMilliseconds: position)
    }

    /// Joins two compatible MP4 clips by copying packets. Use video-only output to omit the source audio.
    public func concatMP4(_ first: Data, following second: Data, preserveAAC: Bool = true) async throws -> Data {
        try await perform { token in
            try DSHFFmpegProcessor.concatMP4(first, following: second, preserveAAC: preserveAAC, cancellation: token)
        }
    }

    func run(_ operation: Operation, data: Data, audioMode: AudioMode, videoFilter: String?,
             wav: WAVOptions? = nil, videoWindow: VideoWindow? = nil, videoFrameRate: String? = nil,
             pngStartMilliseconds: Int = 0) async throws -> Data {
        guard audioMode == .videoOnly || operation.outputExtension == "mp4" else { throw MediaError.invalidAudioOption }
        return try await perform { token in
            func transcode(_ codec: DSHFFmpegVideoCodec) throws -> Data {
                try DSHFFmpegProcessor.transcodeVideoMP4(data, codec: codec, audioMode: audioMode.native, videoFilter: videoFilter,
                                                        videoFrameRate: videoFrameRate,
                                                        startMilliseconds: videoWindow?.startMilliseconds ?? 0,
                                                        durationMilliseconds: videoWindow?.durationMilliseconds ?? 0,
                                                        cancellation: token)
            }
            switch operation {
            case .probe:
                let metadata = try DSHFFmpegProcessor.probe(data, cancellation: token)
                return try JSONSerialization.data(withJSONObject: metadata, options: .sortedKeys)
            case .firstFrame:
                return try DSHFFmpegProcessor.videoFramePNG(data, atMilliseconds: pngStartMilliseconds,
                                                           videoFilter: videoFilter, cancellation: token)
            case .audio:
                let wav = wav ?? WAVOptions()
                return try DSHFFmpegProcessor.extractWAV(data, audioTrack: wav.audioTrack ?? -1,
                                                         sampleRate: wav.sampleRate, channels: wav.channels,
                                                         startMilliseconds: wav.startMilliseconds,
                                                         durationMilliseconds: wav.durationMilliseconds,
                                                         volume: wav.volume, cancellation: token)
            case .transcodeMPEG4:
                return try transcode(.MPEG4)
            case .transcodeH264:
                return try transcode(.H264)
            case .transcodeHEVC:
                return try transcode(.HEVC)
            }
        }
    }

    func commandProbe(data: Data, streams: Bool, format: Bool, chapters: Bool = false, json: Bool) async throws -> String {
        var selected: DSHFFmpegProbeSections = []
        if streams { selected.insert(.streams) }
        if format { selected.insert(.format) }
        if chapters { selected.insert(.chapters) }
        let sections = selected
        return try await perform { token in
            try DSHFFmpegProcessor.commandProbe(data, sections: sections, json: json, cancellation: token)
        }
    }

    private func perform<Value: Sendable>(
        _ operation: @escaping @Sendable (DSHFFmpegCancellation) throws -> Value
    ) async throws -> Value {
        guard !busy else { throw MediaError.busy }
        try Task.checkCancellation()
        busy = true
        defer { busy = false }
        let cancellation = Cancellation()

        return try await withTaskCancellationHandler {
            let value = try await Task.detached(priority: .userInitiated) { try operation(cancellation.token) }.value
            try Task.checkCancellation()
            return value
        } onCancel: {
            cancellation.token.cancel()
        }
    }
}

public struct DSHMediaWorkspaceTool: Sendable {
    public static let inputLimit = 32 * 1024 * 1024
    let workspace: DSHWorkspace
    let readSelectedFile: @Sendable (String) async throws -> Data?
    let processor: DSHMediaProcessor

    public init(workspace: DSHWorkspace, selectedFiles: Set<String>, processor: DSHMediaProcessor = .init()) {
        self.init(workspace: workspace, processor: processor) { path in
            guard selectedFiles.contains(path) else { return nil }
            return try await workspace.read(path, maxBytes: Self.inputLimit)
        }
    }

    /// Supplies bytes from a current, host-authorized workspace selection.
    public init(workspace: DSHWorkspace, processor: DSHMediaProcessor = .init(),
                readSelectedFile: @escaping @Sendable (String) async throws -> Data?) {
        self.workspace = workspace
        self.readSelectedFile = readSelectedFile
        self.processor = processor
    }

    /// The host registers this tool with its dispatcher and approves each requested operation.
    public var tool: DSHHostTool {
        DSHHostTool(
            name: "host_workspace_media",
            description: "Inspect selected media, export a first frame or mono WAV, or transcode to MP4 with optional AAC audio.",
            parameters: [
                "type": .string("object"),
                "properties": .object([
                    "path": .object(["type": .string("string")]),
                    "operation": .object(["type": .string("string"), "enum": .array(
                        DSHMediaProcessor.Operation.allCases.map { .string($0.rawValue) }
                    )]),
                    "preserveAAC": .object([
                        "type": .string("boolean"),
                        "description": .string("Copy the input's first existing AAC track. Use only if audioMode is omitted.")
                    ]),
                    "audioMode": .object([
                        "type": .string("string"),
                        "enum": .array(DSHMediaProcessor.AudioMode.allCases.map { .string($0.rawValue) }),
                        "description": .string("MP4 audio defaults to videoOnly. copyAAC copies existing AAC. encodeAAC encodes the first audio track at 48 kHz.")
                    ])
                ]),
                "required": .array([.string("path"), .string("operation")]),
                "additionalProperties": .bool(false)
            ]
        ) { request in
            guard let path = request["path"]?.string,
                  let name = request["operation"]?.string,
                  let operation = DSHMediaProcessor.Operation(rawValue: name) else {
                return DSHHostToolResult(text: "Select a workspace media file and a supported operation.", isError: true)
            }

            let preserveAAC: Bool
            switch request["preserveAAC"] {
            case nil: preserveAAC = false
            case .bool(let enabled)?: preserveAAC = enabled
            default: return DSHHostToolResult(text: "preserveAAC must be true or false.", isError: true)
            }
            let audioMode: DSHMediaProcessor.AudioMode
            if let value = request["audioMode"] {
                guard request["preserveAAC"] == nil, let name = value.string,
                      let mode = DSHMediaProcessor.AudioMode(rawValue: name) else {
                    return DSHHostToolResult(text: "Select one valid MP4 audioMode or use preserveAAC.", isError: true)
                }
                audioMode = mode
            } else {
                audioMode = preserveAAC ? .copyAAC : .videoOnly
            }
            guard (audioMode == .videoOnly && request["audioMode"] == nil) || operation.outputExtension == "mp4" else {
                return DSHHostToolResult(text: "AAC preservation and encoding are available for MP4 transcoding.", isError: true)
            }
            guard let bytes = try await readSelectedFile(path), bytes.count <= Self.inputLimit else {
                return DSHHostToolResult(text: "Select a supported workspace media file in the host.", isError: true)
            }
            let result = try await processor.run(operation, data: bytes, audioMode: audioMode)
            guard let suffix = operation.outputExtension else {
                return DSHHostToolResult(text: String(decoding: result, as: UTF8.self))
            }

            let output = "media-results/\(UUID().uuidString).\(suffix)"
            try await workspace.createDirectory("media-results")
            try Task.checkCancellation()
            try await workspace.write(result, to: output)
            return DSHHostToolResult(text: "Created \(output)")
        }
    }
}
