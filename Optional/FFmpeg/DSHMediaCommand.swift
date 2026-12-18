import DSHRuntime
@preconcurrency import DSHFFmpeg
import Foundation

/// Executes the supported ffprobe/ffmpeg arguments against host-selected media.
/// Input and output paths are workspace-relative; libav receives only bytes.
public struct DSHMediaCommand: Sendable {
    public enum Program: String, CaseIterable, Sendable { case ffmpeg, ffprobe }

    public struct Result: Codable, Sendable {
        public let exitCode: Int
        public let stdout: String
        public let stderr: String
        public let outputPath: String?
    }

    private let media: DSHMediaWorkspaceTool

    public init(media: DSHMediaWorkspaceTool) { self.media = media }

    public func run(_ program: Program, arguments: [String]) async throws -> Result {
        try Task.checkCancellation()
        if arguments == ["-version"] {
            return .init(exitCode: 0, stdout: "\(program.rawValue) version \(DSHFFmpegProcessor.ffmpegVersion)\n",
                         stderr: "", outputPath: nil)
        }
        guard arguments.count <= 32, !arguments.isEmpty,
              arguments.reduce(0, { $0 + $1.utf8.count }) <= 4_096 else {
            return Self.failure(2, "Supply up to 32 bounded arguments.")
        }
        do {
            switch program {
            case .ffprobe:
                let options = try Self.parseProbe(arguments)
                let bytes = try await readInput(options.input)
                let text = try await media.processor.commandProbe(data: bytes, streams: options.streams,
                                                                  format: options.format, chapters: options.chapters,
                                                                  json: options.json)
                let stdout = try options.filter(text)
                return .init(exitCode: 0, stdout: stdout, stderr: "", outputPath: nil)
            case .ffmpeg:
                if arguments.first == "-concat" {
                    let options = try Self.parseConcat(Array(arguments.dropFirst()))
                    let first = try await readInput(options.first)
                    try Task.checkCancellation()
                    let second = try await readInput(options.second)
                    guard first.count <= DSHMediaWorkspaceTool.inputLimit - second.count else {
                        throw CommandError.concatInputLimit
                    }
                    let bytes = try await media.processor.concatMP4(first, following: second, preserveAAC: options.preserveAAC)
                    return try await publish(bytes, at: options.output)
                }
                let options = try Self.parseConversion(arguments)
                let bytes = try await readInput(options.input)
                let output = try await media.processor.run(options.operation, data: bytes, audioMode: options.audio,
                                                           videoFilter: options.videoFilter, wav: options.wav,
                                                           videoWindow: options.videoWindow, videoFrameRate: options.videoFrameRate,
                                                           pngStartMilliseconds: options.pngStartMilliseconds)
                return try await publish(output, at: options.output)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch CommandError.unsupportedArguments {
            return Self.failure(2, "Unsupported arguments for the in-process \(program.rawValue) command.")
        } catch CommandError.unselectedInput {
            let selection = arguments.first == "-concat" ? "each input file" : "the input file"
            return Self.failure(2, "Select \(selection) in the host before running this command.")
        } catch CommandError.concatInputLimit {
            return Self.failure(2, "The two MP4 source files must total no more than 32 MiB.")
        } catch DSHWorkspaceError.fileSystem(EEXIST) {
            return Self.failure(1, "The output file already exists.")
        } catch DSHMediaProcessor.MediaError.busy {
            return Self.failure(1, "A workspace media command is already running.")
        } catch {
            try Task.checkCancellation()
            if arguments.first == "-concat" {
                return Self.failure(1, "The two MP4 clips could not be joined. Choose clips with matching stream settings and contiguous timing.")
            }
            return Self.failure(1, "FFmpeg could not process the selected media within this command's limits.")
        }
    }

    public var tool: DSHHostTool {
        DSHHostTool(name: "host_workspace_media_command",
                    description: "ffprobe: -show_streams, -show_format, -show_chapters, JSON -select_streams a:N/v:N. " +
                        "PNG: -ss after -i, -an -frames:v 1. PNG/MP4 -vf: scale,crop,pad,transpose,hflip,vflip. " +
                        "WAV: -ac 1/2 -ar 8000–48000, -map 0:a:N, -ss/-t, -af volume. MP4: -ss/-t with -an or -c:a aac, " +
                        "-r 1–60 or 24000/1001, 30000/1001, 60000/1001. Join selected MP4s: -concat -i FIRST.mp4 -i SECOND.mp4 -c copy, optionally -an. " +
                        "Use new output files under media-results/.",
                    parameters: [
                        "type": .string("object"),
                        "properties": .object([
                            "program": .object(["type": .string("string"), "enum": .array(Program.allCases.map { .string($0.rawValue) })]),
                            "arguments": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                        ]),
                        "required": .array([.string("program"), .string("arguments")]),
                        "additionalProperties": .bool(false),
                    ]) { input in
            guard input.object?.count == 2,
                  let program = input["program"]?.string.flatMap(Program.init(rawValue:)),
                  let values = input["arguments"]?.array else {
                return .init(text: "Supply a program and its argument array.", isError: true)
            }
            let arguments = values.compactMap(\.string)
            guard arguments.count == values.count else { return .init(text: "Pass arguments as strings.", isError: true) }
            let result = try await run(program, arguments: arguments)
            return .init(text: String(decoding: try JSONEncoder().encode(result), as: UTF8.self), isError: result.exitCode != 0)
        }
    }

    private enum CommandError: Error { case unsupportedArguments, unselectedInput, invalidMetadata, concatInputLimit }

    private struct ProbeStreamFilter {
        let codecType: String
        let ordinal: Int?

        init(_ specifier: String) throws {
            let parts = specifier.split(separator: ":", omittingEmptySubsequences: false)
            switch parts.first {
            case "a": codecType = "audio"
            case "v": codecType = "video"
            default: throw CommandError.unsupportedArguments
            }
            if parts.count == 1 {
                ordinal = nil
            } else {
                guard parts.count == 2, let index = DSHMediaCommand.decimalInteger(parts[1], digits: 2),
                      index <= 31 else { throw CommandError.unsupportedArguments }
                ordinal = index
            }
        }
    }

    private struct Probe {
        var input = ""
        var streams = false
        var format = false
        var chapters = false
        var json = false
        var entries: [String: Set<String>] = [:]
        var streamFilter: ProbeStreamFilter?

        func filter(_ text: String) throws -> String {
            guard !entries.isEmpty || streamFilter != nil else { return text }
            guard var metadata = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                throw CommandError.invalidMetadata
            }
            if var listed = metadata["streams"] as? [[String: Any]] {
                if let streamFilter {
                    listed = listed.filter { $0["codec_type"] as? String == streamFilter.codecType }
                    if let ordinal = streamFilter.ordinal {
                        listed = listed.indices.contains(ordinal) ? [listed[ordinal]] : []
                    }
                }
                if let fields = entries["stream"] { listed = listed.map { $0.filter { fields.contains($0.key) } } }
                metadata["streams"] = listed
            }
            if let fields = entries["format"], let container = metadata["format"] as? [String: Any] {
                metadata["format"] = container.filter { fields.contains($0.key) }
            }
            if let fields = entries["chapter"], let listed = metadata["chapters"] as? [[String: Any]] {
                metadata["chapters"] = listed.map { $0.filter { fields.contains($0.key) } }
            }
            let output = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
            guard output.count < 256 * 1024 else { throw CommandError.invalidMetadata }
            return String(decoding: output, as: UTF8.self) + "\n"
        }
    }

    private struct Conversion {
        let input: String
        let output: String
        let operation: DSHMediaProcessor.Operation
        let audio: DSHMediaProcessor.AudioMode
        let videoFilter: String?
        var wav: DSHMediaProcessor.WAVOptions? = nil
        var videoWindow: DSHMediaProcessor.VideoWindow? = nil
        var videoFrameRate: String? = nil
        var pngStartMilliseconds = 0
    }

    private func readInput(_ path: String) async throws -> Data {
        guard let data = try await media.readSelectedFile(path), !data.isEmpty, data.count <= DSHMediaWorkspaceTool.inputLimit else {
            throw CommandError.unselectedInput
        }
        return data
    }

    private func publish(_ data: Data, at path: String) async throws -> Result {
        try Task.checkCancellation()
        try await media.workspace.createDirectory("media-results")
        try Task.checkCancellation()
        try await media.workspace.write(data, to: path)
        return .init(exitCode: 0, stdout: "", stderr: "", outputPath: path)
    }

    private static func failure(_ code: Int, _ message: String) -> Result {
        .init(exitCode: code, stdout: "", stderr: message + "\n", outputPath: nil)
    }

    private static func parseProbe(_ arguments: [String]) throws -> Probe {
        var probe = Probe()
        var tokens = arguments.makeIterator()
        while let option = tokens.next() {
            switch option {
            case "-hide_banner": continue
            case "-v", "-loglevel": try consumeLogLevel(&tokens)
            case "-show_streams": probe.streams = true
            case "-show_format": probe.format = true
            case "-show_chapters": probe.chapters = true
            case "-of", "-print_format", "-output_format":
                guard let writer = tokens.next(), writer == "json" || writer == "default" else { throw CommandError.unsupportedArguments }
                probe.json = writer == "json"
            case "-select_streams":
                guard let stream = tokens.next() else { throw CommandError.unsupportedArguments }
                probe.streamFilter = try ProbeStreamFilter(stream)
                probe.streams = true
            case "-show_entries":
                guard let projection = tokens.next(), probe.entries.isEmpty else { throw CommandError.unsupportedArguments }
                probe.entries = try parseEntries(projection)
                probe.streams = probe.streams || probe.entries["stream"] != nil
                probe.format = probe.format || probe.entries["format"] != nil
                probe.chapters = probe.chapters || probe.entries["chapter"] != nil
            case "-i":
                guard probe.input.isEmpty, let path = tokens.next(), validRelativePath(path) else { throw CommandError.unsupportedArguments }
                probe.input = path
            default:
                guard !option.hasPrefix("-"), probe.input.isEmpty, validRelativePath(option) else { throw CommandError.unsupportedArguments }
                probe.input = option
            }
        }
        guard !probe.input.isEmpty, probe.streams || probe.format || probe.chapters,
              probe.json || (probe.entries.isEmpty && probe.streamFilter == nil) else { throw CommandError.unsupportedArguments }
        return probe
    }

    private static func parseEntries(_ projection: String) throws -> [String: Set<String>] {
        var selected: [String: Set<String>] = [:]
        for clause in projection.split(separator: ":", omittingEmptySubsequences: false) {
            let pair = clause.split(separator: "=", omittingEmptySubsequences: false)
            guard pair.count == 2 else { throw CommandError.unsupportedArguments }
            let section = String(pair[0])
            let keys = pair[1].split(separator: ",", omittingEmptySubsequences: false)
            guard ["stream", "format", "chapter"].contains(section), selected[section] == nil,
                  (1...32).contains(keys.count), keys.allSatisfy({ !$0.isEmpty && $0.utf8.count < 48 &&
                      $0.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
                  }) else { throw CommandError.unsupportedArguments }
            selected[section] = Set(keys.map(String.init))
        }
        guard !selected.isEmpty else { throw CommandError.unsupportedArguments }
        return selected
    }

    private struct Concat {
        let first: String
        let second: String
        let output: String
        let preserveAAC: Bool
    }

    private static func parseConcat(_ arguments: [String]) throws -> Concat {
        var selected: [String] = []
        var output: String?
        var copy = false
        var audio = true
        var tokens = arguments.makeIterator()
        while let option = tokens.next() {
            guard output == nil else { throw CommandError.unsupportedArguments }
            switch option {
            case "-hide_banner", "-nostdin", "-n": continue
            case "-v", "-loglevel": try consumeLogLevel(&tokens)
            case "-i":
                guard selected.count < 2, let path = tokens.next(), validRelativePath(path),
                      (path as NSString).pathExtension.lowercased() == "mp4", !selected.contains(path) else {
                    throw CommandError.unsupportedArguments
                }
                selected.append(path)
            case "-c":
                guard selected.count == 2, !copy, tokens.next() == "copy" else { throw CommandError.unsupportedArguments }
                copy = true
            case "-an":
                guard selected.count == 2, audio else { throw CommandError.unsupportedArguments }
                audio = false
            default:
                guard selected.count == 2, copy, validOutputPath(option),
                      (option as NSString).pathExtension.lowercased() == "mp4" else { throw CommandError.unsupportedArguments }
                output = option
            }
        }
        guard let output else { throw CommandError.unsupportedArguments }
        return .init(first: selected[0], second: selected[1], output: output, preserveAAC: audio)
    }

    private static func parseConversion(_ arguments: [String]) throws -> Conversion {
        var input: String?
        var output: String?
        var options: [String: String] = [:]
        var tokens = arguments.makeIterator()
        while let option = tokens.next() {
            guard output == nil else { throw CommandError.unsupportedArguments }
            switch option {
            case "-hide_banner", "-nostdin", "-n": continue
            case "-v", "-loglevel": try consumeLogLevel(&tokens)
            case "-i":
                guard input == nil, let path = tokens.next(), validRelativePath(path) else { throw CommandError.unsupportedArguments }
                input = path
            case "-vn", "-an":
                guard input != nil, options.updateValue("1", forKey: option) == nil else { throw CommandError.unsupportedArguments }
            case "-frames:v", "-ac", "-ar", "-c:a", "-c:v", "-vf", "-ss", "-t", "-af", "-map", "-r":
                guard input != nil, let value = tokens.next(), options.updateValue(value, forKey: option) == nil else {
                    throw CommandError.unsupportedArguments
                }
            default:
                guard input != nil, validOutputPath(option) else {
                    throw CommandError.unsupportedArguments
                }
                output = option
            }
        }
        guard let input, let output else { throw CommandError.unsupportedArguments }
        let videoFilter = options.removeValue(forKey: "-vf")
        if let videoFilter, !DSHFFmpegProcessor.acceptsVideoFilter(videoFilter) { throw CommandError.unsupportedArguments }
        switch (output as NSString).pathExtension.lowercased() {
        case "png":
            let start = options.removeValue(forKey: "-ss") ?? "0"
            guard options == ["-frames:v": "1", "-an": "1"],
                  let position = thousandths(start), position <= 300_000 else { throw CommandError.unsupportedArguments }
            return .init(input: input, output: output, operation: .firstFrame, audio: .videoOnly, videoFilter: videoFilter,
                         pngStartMilliseconds: position)
        case "wav" where videoFilter == nil:
            let wav = try parseWAVOptions(&options)
            guard options == ["-vn": "1", "-c:a": "pcm_s16le"] else {
                throw CommandError.unsupportedArguments
            }
            return .init(input: input, output: output, operation: .audio, audio: .videoOnly, videoFilter: nil, wav: wav)
        case "mp4":
            let window = try parseVideoWindow(&options)
            let frameRate = options.removeValue(forKey: "-r")
            if let frameRate, !DSHFFmpegProcessor.acceptsVideoFrameRate(frameRate) { throw CommandError.unsupportedArguments }
            let encoders: [String: DSHMediaProcessor.Operation] = [
                "mpeg4": .transcodeMPEG4, "h264_videotoolbox": .transcodeH264, "hevc_videotoolbox": .transcodeHEVC,
            ]
            guard options.count == 2, let codec = options["-c:v"], let operation = encoders[codec] else {
                throw CommandError.unsupportedArguments
            }
            let audio: DSHMediaProcessor.AudioMode
            switch options["-c:a"] {
            case nil where options["-an"] == "1": audio = .videoOnly
            case "aac": audio = .encodeAAC
            case "copy": audio = .copyAAC
            default: throw CommandError.unsupportedArguments
            }
            guard window == nil || audio != .copyAAC else { throw CommandError.unsupportedArguments }
            return .init(input: input, output: output, operation: operation, audio: audio, videoFilter: videoFilter,
                         videoWindow: window, videoFrameRate: frameRate)
        default: throw CommandError.unsupportedArguments
        }
    }

    private static func parseVideoWindow(_ options: inout [String: String]) throws -> DSHMediaProcessor.VideoWindow? {
        let start = options.removeValue(forKey: "-ss")
        let duration = options.removeValue(forKey: "-t")
        guard start != nil || duration != nil else { return nil }
        guard let duration, let durationMilliseconds = thousandths(duration), (1...15_000).contains(durationMilliseconds),
              let startMilliseconds = thousandths(start ?? "0"), startMilliseconds <= 300_000 else {
            throw CommandError.unsupportedArguments
        }
        return .init(startMilliseconds: startMilliseconds, durationMilliseconds: durationMilliseconds)
    }

    private static func parseWAVOptions(_ options: inout [String: String]) throws -> DSHMediaProcessor.WAVOptions {
        let map = options.removeValue(forKey: "-map")
        var track: Int?
        if let map {
            guard map.hasPrefix("0:a:"), let index = decimalInteger(map.dropFirst(4), digits: 2), index <= 31 else {
                throw CommandError.unsupportedArguments
            }
            track = index
        }
        let start = options.removeValue(forKey: "-ss")
        let length = options.removeValue(forKey: "-t")
        let gain = options.removeValue(forKey: "-af")
        guard let channelOption = options.removeValue(forKey: "-ac"), ["1", "2"].contains(channelOption),
              let channels = Int(channelOption), let rateOption = options.removeValue(forKey: "-ar"),
              let sampleRate = decimalInteger(rateOption, digits: 5), (8_000...48_000).contains(sampleRate),
              let startMilliseconds = thousandths(start ?? "0"), startMilliseconds <= 300_000,
              let durationMilliseconds = thousandths(length ?? "0"), durationMilliseconds <= 60_000,
              length == nil || durationMilliseconds > 0 else { throw CommandError.unsupportedArguments }
        let volume = try gain.map(parseVolume) ?? 1
        return .init(audioTrack: track, sampleRate: sampleRate, channels: channels, startMilliseconds: startMilliseconds,
                     durationMilliseconds: durationMilliseconds, volume: volume)
    }

    private static func parseVolume(_ filter: String) throws -> Double {
        guard filter.hasPrefix("volume=") else { throw CommandError.unsupportedArguments }
        let value = filter.dropFirst("volume=".count)
        if value.hasSuffix("dB") {
            let decibels = value.dropLast(2)
            let negative = decibels.hasPrefix("-")
            let unsigned = negative || decibels.hasPrefix("+") ? decibels.dropFirst() : decibels
            guard let magnitude = thousandths(unsigned), magnitude <= (negative ? 60_000 : 12_000) else {
                throw CommandError.unsupportedArguments
            }
            return pow(10, (negative ? -Double(magnitude) : Double(magnitude)) / 20_000)
        }
        guard let gain = thousandths(value), gain <= 4_000 else { throw CommandError.unsupportedArguments }
        return Double(gain) / 1000
    }

    private static func decimalInteger(_ text: some StringProtocol, digits: Int) -> Int? {
        guard (1...digits).contains(text.utf8.count), text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(text)
    }

    private static func thousandths(_ text: some StringProtocol) -> Int? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let whole = decimalInteger(parts[0], digits: 3) else { return nil }
        if parts.count == 1 { return whole * 1000 }
        guard let fraction = decimalInteger(parts[1], digits: 3) else { return nil }
        return whole * 1000 + fraction * [1_000, 100, 10, 1][parts[1].utf8.count]
    }

    private static func consumeLogLevel(_ tokens: inout IndexingIterator<[String]>) throws {
        guard let value = tokens.next(), value == "error" || value == "quiet" else { throw CommandError.unsupportedArguments }
    }

    private static func validRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, path != "-", path.utf8.count <= 1_024, !path.contains(":"), !path.contains("\\"),
              !path.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return false }
        return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func validOutputPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts[0] == "media-results" && validRelativePath(path)
    }
}

public extension DSHMediaWorkspaceTool {
    var commandTool: DSHHostTool { DSHMediaCommand(media: self).tool }
}
