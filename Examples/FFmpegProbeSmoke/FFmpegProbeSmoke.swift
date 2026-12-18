import Darwin
import DSHRuntime
import Foundation

@main
struct FFmpegProbeSmoke {
    private struct CheckError: Error { let name: String }

    private struct Track: Decodable, Equatable {
        let index: Int
        let channels: Int?
    }

    private struct Probe: Decodable {
        let streams: [Track]
    }

    private struct Chapter: Decodable, Equatable {
        let start: Int
        let end: Int
        let timeBase: String
        let tags: [String: String]

        enum CodingKeys: String, CodingKey {
            case start, end, tags
            case timeBase = "time_base"
        }
    }

    private struct Chapters: Decodable {
        let chapters: [Chapter]
    }

    static func main() async {
        do {
            try await verify(arguments: Array(CommandLine.arguments.dropFirst()))
        } catch {
            print("FFmpeg probe check failed: \(error)")
            exit(1)
        }
    }

    private static func verify(arguments: [String]) async throws {
        guard arguments.count == 3 else { throw CheckError(name: "Expected three fixture paths") }
        let workspace = try DSHWorkspace(id: "ffprobe-smoke-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        try await workspace.write(Data(contentsOf: URL(fileURLWithPath: arguments[0])), to: "audio-tracks.mov")
        try await workspace.write(Data(contentsOf: URL(fileURLWithPath: arguments[1])), to: "interleaved-tracks.mov")
        try await workspace.write(Data(contentsOf: URL(fileURLWithPath: arguments[2])), to: "chapters.mp4")
        let command = DSHMediaCommand(media: .init(workspace: workspace,
                                                   selectedFiles: ["audio-tracks.mov", "interleaved-tracks.mov", "chapters.mp4"]))

        func tracks(_ selector: String, in source: String) async throws -> [Track] {
            let result = try await command.run(.ffprobe, arguments: ["-of", "json", "-select_streams", selector,
                                                                   "-show_entries", "stream=index,channels", source])
            guard result.exitCode == 0 else { throw CheckError(name: "Could not select \(selector)") }
            return try JSONDecoder().decode(Probe.self, from: Data(result.stdout.utf8)).streams
        }

        let mono = Track(index: 1, channels: 1)
        let stereo = Track(index: 2, channels: 2)
        let allAudio = try await tracks("a", in: "audio-tracks.mov")
        let firstAudio = try await tracks("a:0", in: "audio-tracks.mov")
        let secondAudio = try await tracks("a:1", in: "audio-tracks.mov")
        let missingAudio = try await tracks("a:2", in: "audio-tracks.mov")
        let secondVideo = try await tracks("v:1", in: "interleaved-tracks.mov")
        let interleavedAudio = try await tracks("a:1", in: "interleaved-tracks.mov")
        let missingVideo = try await tracks("v:31", in: "interleaved-tracks.mov")
        guard allAudio == [mono, stereo], firstAudio == [mono], secondAudio == [stereo],
              missingAudio.isEmpty, secondVideo == [.init(index: 2, channels: nil)],
              interleavedAudio == [.init(index: 3, channels: 2)], missingVideo.isEmpty else {
            throw CheckError(name: "Stream ordinals or field projection do not match container order")
        }

        for selector in ["a:32", "a:-1", "a:", "a:1:0", "a:+1", "a:１", "s:0"] {
            let result = try await command.run(.ffprobe, arguments: ["-of", "json", "-select_streams", selector, "audio-tracks.mov"])
            guard result.exitCode == 2 && result.stdout.isEmpty else { throw CheckError(name: "Accepted invalid selector \(selector)") }
        }
        let denied = try await command.run(.ffprobe, arguments: ["-of", "json", "-select_streams", "a:1", "unselected.mov"])
        guard denied.exitCode == 2 && denied.stdout.isEmpty && denied.stderr.contains("Select the input file") else {
            throw CheckError(name: "Unselected file was accepted")
        }
        try await verifyChapters(command)

        let checks = ["indexedAudio": true, "indexedVideo": true, "containerOrder": true, "absentStream": true,
                      "invalidSelectorRejected": true, "unselectedInputRejected": true,
                      "chapterTimesAndTitles": true, "chapterDefaultText": true, "chapterFieldProjection": true,
                      "noChapters": true]
        let report = try JSONSerialization.data(withJSONObject: checks, options: [.sortedKeys])
        print(String(decoding: report, as: UTF8.self))
    }

    private static func verifyChapters(_ command: DSHMediaCommand) async throws {
        let json = try await command.run(.ffprobe, arguments: ["-show_chapters", "-of", "json", "chapters.mp4"])
        guard json.exitCode == 0,
              try JSONDecoder().decode(Chapters.self, from: Data(json.stdout.utf8)).chapters == [
                  .init(start: 0, end: 400, timeBase: "1/1000", tags: ["title": "Opening"]),
                  .init(start: 400, end: 1000, timeBase: "1/1000", tags: ["title": "第二章"]),
              ] else { throw CheckError(name: "Incorrect MP4 chapter titles or boundaries") }

        let text = try await command.run(.ffprobe, arguments: ["-show_chapters", "chapters.mp4"])
        guard text.exitCode == 0 && text.stdout.contains("[CHAPTER]\n") &&
            text.stdout.contains("TAG:title=第二章\n") else { throw CheckError(name: "Missing chapter in default text writer") }

        let projected = try await command.run(.ffprobe, arguments: ["-of", "json", "-show_entries",
                                                                    "chapter=start,end:format=filename", "chapters.mp4"])
        let metadata = try JSONSerialization.jsonObject(with: Data(projected.stdout.utf8)) as? [String: Any]
        let listed = metadata?["chapters"] as? [[String: Int]]
        guard projected.exitCode == 0 && listed == [["start": 0, "end": 400], ["start": 400, "end": 1000]] &&
            metadata?["format"] as? [String: String] == ["filename": "workspace-input"] else {
            throw CheckError(name: "Chapter field projection or anonymous filename is incorrect")
        }

        let empty = try await command.run(.ffprobe, arguments: ["-of", "json", "-show_chapters", "audio-tracks.mov"])
        guard empty.exitCode == 0,
              try JSONDecoder().decode(Chapters.self, from: Data(empty.stdout.utf8)).chapters.isEmpty else {
            throw CheckError(name: "Unexpected chapters in unmarked MOV")
        }
    }
}
