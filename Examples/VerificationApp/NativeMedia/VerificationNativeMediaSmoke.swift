#if DEBUG && targetEnvironment(simulator)
import DSHRuntime
import Foundation
import SwiftUI

@MainActor
struct VerificationNativeMediaSmokeView: View {
    private let runID: UUID
    private let endpoint: URL
    private let verifyFFmpegVersion: Bool
    @State private var started = false
    @State private var summary = "Checking CPython and FFmpeg"

    init?(arguments: [String]) {
        guard let flag = arguments.firstIndex(of: "--dsh-native-media-smoke"),
              let id = arguments.dropFirst(flag + 1).first.flatMap(UUID.init(uuidString:)),
              let port = arguments.dropFirst(flag + 2).first.flatMap(UInt16.init), port > 0,
              let endpoint = URL(string: "http://127.0.0.1:\(port)/v1") else { return nil }
        runID = id
        self.endpoint = endpoint
        verifyFFmpegVersion = arguments.contains("--dsh-native-media-verify-ffmpeg-version")
    }

    var body: some View {
        Text(summary)
            .padding()
            .task {
                guard !started else { return }
                started = true
                await run()
            }
    }

    private struct CheckFailed: Error {}

    private func run() async {
        var checks: [String] = []
        var failedStep = "prepare"
        var runtimeInfo: DSHValue = .null
        let report = URL.documentsDirectory.appendingPathComponent("native-media-\(runID.uuidString).json")
        do {
            let temporary = URL.temporaryDirectory.appendingPathComponent("native-media-\(runID.uuidString)", isDirectory: true)
            let workspace = try DSHWorkspace(id: ".native-media-smoke-\(runID.uuidString)")
            defer {
                try? FileManager.default.removeItem(at: temporary)
                try? FileManager.default.removeItem(at: workspace.rootURL)
            }
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            let textURL = temporary.appendingPathComponent("summary.txt")
            let jsonURL = temporary.appendingPathComponent("summary.json")
            let waveURL = temporary.appendingPathComponent("tone.wav")
            try Data("测试 test\n本机\n".utf8).write(to: textURL)
            try Data(#"{"fixture": 1, "data": [2, 3]}"#.utf8).write(to: jsonURL)
            try Self.waveFixture().write(to: waveURL)
            let tools = VerificationNativeMediaTools()
            let text = try await tools.importFile(from: textURL, workspace: workspace)
            let json = try await tools.importFile(from: jsonURL, workspace: workspace)
            let audio = try await tools.importFile(from: waveURL, workspace: workspace)
            let wrongWorkspace = try DSHWorkspace(id: ".native-media-other-\(runID.uuidString)")
            defer { try? FileManager.default.removeItem(at: wrongWorkspace.rootURL) }
            try require(await tools.selections(workspace: wrongWorkspace).isEmpty)
            failedStep = "bootstrap"
            let runtime = VerificationRuntimeProfile.makeRuntime(
                dataDirectory: temporary.appendingPathComponent("Runtime")
            )
            let dispatcher = DSHHostToolDispatcher(tools: tools.tools(workspace: workspace))
            let client = try await runtime.activateScope(.init(id: "native-media-smoke", workspace: workspace.rootURL,
                model: .init(provider: "openai-compatible", model: "native-media-fixture", baseURL: endpoint,
                             apiKey: "local-native-media-fixture"), tools: dispatcher.tools))

            do {
                failedStep = "embedded-node"
                runtimeInfo = try await client.call("runtime/info")
                try require(VerificationRuntimeProfile.matches(runtimeInfo))
                checks.append(failedStep)
                if verifyFFmpegVersion {
                    failedStep = "allow-ffprobe-version"
                    try await Self.turn(client, dispatcher: dispatcher, name: failedStep, path: audio.path, decision: .allowOnce)
                    checks.append(failedStep)
                }
                for (name, path, decision) in [
                    ("deny-python", text.path, DSHApproval.reject),
                    ("allow-python", text.path, .allowOnce),
                    ("allow-json", json.path, .allowOnce),
                    ("allow-ffprobe-command", audio.path, .allowOnce),
                    ("deny-ffmpeg-command", audio.path, .reject),
                    ("allow-media", audio.path, .allowOnce),
                ] {
                    failedStep = name
                    try await Self.turn(client, dispatcher: dispatcher, name: name, path: path, decision: decision)
                    checks.append(name)
                }

                failedStep = "workspace-output"
                let results = try await workspace.list("media-results")
                try require(results.count == 1 && results.allSatisfy { $0.name != "rejected-command.wav" })
                let wave = try await workspace.read("media-results/\(results[0].name)")
                try require(wave.starts(with: "RIFF".utf8) && wave.count > 44 && Array(wave[22..<28]) == [1, 0, 128, 62, 0, 0])
                checks.append(failedStep)

                failedStep = "deny-modified-python"
                try await workspace.write(Data("changed file".utf8), to: text.path, replaceExisting: true)
                try await Self.turn(client, dispatcher: dispatcher, name: failedStep, path: text.path, decision: .allowOnce)
                checks.append(failedStep)

                failedStep = "deny-revoked-media"
                await tools.revoke(audio.path, workspace: workspace)
                try await Self.turn(client, dispatcher: dispatcher, name: failedStep, path: audio.path, decision: .allowOnce)
                try require(try await workspace.list("media-results").count == 1)
                checks.append(failedStep)
                try await runtime.closeScope()
            } catch {
                try? await runtime.closeScope()
                throw error
            }
            failedStep = ""
        } catch {}
        do {
            var payload: [String: Any] = ["schemaVersion": 1, "runID": runID.uuidString,
                                          "passed": failedStep.isEmpty, "checks": checks, "failedStep": failedStep]
            payload["nodeVersion"] = runtimeInfo["nodeVersion"]?.string
            payload["mobileVersion"] = runtimeInfo["mobileVersion"]?.string
            try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys).write(to: report, options: .atomic)
            summary = failedStep.isEmpty ? "CPython and FFmpeg verified" : "Native media check failed"
        } catch {
            summary = "Native media report unavailable"
        }
    }

    private static func turn(_ client: DSHClient, dispatcher: DSHHostToolDispatcher, name: String,
                             path: String, decision: DSHApproval) async throws {
        let session = try await client.createSession()
        let events = try await client.events()
        try await client.prompt("native-media-fixture \(name) \(path)", sessionID: session)
        var approved = false
        var executed = false
        var completion = ""
        for try await event in events where event.sessionID == session {
            if event.method == "approval/request", let id = event.id {
                guard !approved else { throw CheckFailed() }
                approved = true
                try await client.approve(requestID: id, decision: decision)
            } else if event.method == "tool/execute" {
                guard approved, decision == .allowOnce else { throw CheckFailed() }
                executed = dispatcher.handle(event, client: client)
            } else if event.method == "session.assistant-stream",
                      let text = event.params?["frame"]?["chunk"]?["text"]?.string {
                completion += text
            } else if event.method == "session.event", event.params?["event"]?["type"]?.string == "turn/end" {
                guard approved, executed == (decision == .allowOnce), completion.contains("verified-\(name)") else {
                    throw CheckFailed()
                }
                return
            }
        }
        throw CheckFailed()
    }

    private func require(_ condition: Bool) throws {
        if !condition { throw CheckFailed() }
    }

    private static func waveFixture() -> Data {
        let samples: UInt32 = 1600
        var result = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var ordered = value.littleEndian
            withUnsafeBytes(of: &ordered) { result.append(contentsOf: $0) }
        }
        append(samples * 2 + 36)
        result.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(UInt32(16000))
        append(UInt32(32000))
        append(UInt16(2))
        append(UInt16(16))
        result.append(contentsOf: "data".utf8)
        append(samples * 2)
        for n in 0..<samples { append(Int16(n % 40 < 20 ? 1024 : -1024)) }
        return result
    }
}
#endif
