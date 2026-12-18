#if os(macOS)
import Foundation
import XCTest
@testable import DSHRuntime

final class DSHMacOSRuntimeTests: XCTestCase {
    @MainActor
    func testPinnedNodeRunsSharedEngineAndIsolatesScopes() async throws {
        let node = try nodeExecutable()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine/main.mjs")
        XCTAssertTrue(FileManager.default.fileExists(atPath: engine.path))
        let state = directory.appendingPathComponent("state")
        var runtime: DSHEmbeddedRuntime? = .init(engineScript: engine, dataDirectory: state, nodeExecutable: node)
        let model = DSHModelConfiguration(provider: "openai-compatible", model: "fixture", apiKey: "test-only-key")
        let workspaceA = directory.appendingPathComponent("workspace-a")
        let workspaceB = directory.appendingPathComponent("workspace-b")
        for workspace in [workspaceA, workspaceB] {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        }
        let scopeA = DSHRuntimeScope(id: "test-a", workspace: workspaceA, model: model)
        let scopeB = DSHRuntimeScope(id: "test-b", workspace: workspaceB, model: model)
        let first = try await runtime!.activateScope(scopeA)
        let permissions = try FileManager.default.attributesOfItem(atPath: state.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o700)
        let info = try await first.call("runtime/info")
        XCTAssertEqual(info["platform"]?.string, "darwin")
        XCTAssertEqual(info["nodeVersion"]?.string, "24.23.0")
        let session = try await first.createSession()
        try await runtime!.closeScope()
        do {
            _ = try await first.call("runtime/info")
            XCTFail("The closed account still has access")
        } catch DSHTransportError.httpStatus(401) {}

        let second = try await runtime!.activateScope(scopeB)
        do {
            _ = try await second.resume(sessionID: session)
            XCTFail("The second account opened the first account's session")
        } catch is DSHRPCError {}
        try await runtime!.closeScope()
        let restored = try await runtime!.activateScope(scopeA)
        _ = try await restored.resume(sessionID: session)
        runtime = nil

        for _ in 0..<25 {
            do { _ = try await restored.call("runtime/info") }
            catch is URLError { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("The worker remained reachable after releasing the runtime owner")
    }

    @MainActor
    func testScheduleObservationReturnsTypedErrorsThroughTheEmbeddedRuntime() async throws {
        let node = try nodeExecutable()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine/main.mjs")
        let workspace = directory.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        let runtime = DSHEmbeddedRuntime(
            engineScript: engine, dataDirectory: directory.appendingPathComponent("state"), nodeExecutable: node)
        let model = DSHModelConfiguration(provider: "openai-compatible", model: "fixture", apiKey: "test-only-key")
        let client = try await runtime.activateScope(DSHRuntimeScope(id: "observation-test", workspace: workspace, model: model))
        let session = try await client.createSession()
        let task = try await client.createSchedule(
            title: "Observation error test", prompt: "Persisted instruction", timing: .after(seconds: 3600), sessionID: session)
        try await client.updateSchedule(id: task.id, change: .init(active: false))
        do {
            try await client.submitScheduleObservation(id: task.id, text: String(repeating: "/", count: 9 * 1024 * 1024))
            XCTFail("A paused task accepted an observation")
        } catch DSHScheduleObservationError.taskInactive {}
        do {
            try await client.submitScheduleObservation(id: task.id, text: String(repeating: "\0", count: 2 * 1024 * 1024))
            XCTFail("An oversized observation was accepted")
        } catch DSHScheduleObservationError.inputTooLarge {}
        do {
            try await client.submitScheduleObservation(id: "missing-schedule", text: "Fixture observation")
            XCTFail("A missing task accepted an observation")
        } catch DSHScheduleObservationError.taskUnavailable {}
        let receipts = try await client.scheduleDeliveries(id: task.id)
        XCTAssertTrue(receipts.records.isEmpty)
        try await runtime.closeScope()
    }

    @MainActor
    func testCancellationStopsWorkerBeforeReadiness() async throws {
        let node = try nodeExecutable()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: directory.path)
        let engine = directory.appendingPathComponent("slow-engine.mjs")
        try Data(#"""
        import { writeFileSync } from 'node:fs';
        const [,, readyPath, markerArgument, directory] = process.argv;
        if (markerArgument !== 'macos-parent-pipe') process.exit(2);
        const stop = () => {
          writeFileSync(directory + '/stopped', 'yes');
          process.exit(0);
        };
        process.once('SIGTERM', stop);
        process.stdin.once('end', stop);
        process.stdin.resume();
        writeFileSync(directory + '/started', 'yes');
        """#.utf8).write(to: engine)
        let runtime = DSHEmbeddedRuntime(engineScript: engine, dataDirectory: directory, nodeExecutable: node)
        let startup = Task { try await runtime.start() }
        defer { startup.cancel() }
        try await waitForFile(directory.appendingPathComponent("started"))
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o750)
        startup.cancel()
        do {
            _ = try await startup.value
            XCTFail("A cancelled startup succeeded")
        } catch is CancellationError {}
        try await waitForFile(directory.appendingPathComponent("stopped"))
    }

    @MainActor
    func testMCPConfigurationPreviewFromSwift() async throws {
        let node = try nodeExecutable()
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("engine/main.mjs")
        let runtime = DSHEmbeddedRuntime(engineScript: engine, dataDirectory: directory, nodeExecutable: node)
        let client = try await runtime.start()
        let support = try await client.featureSupport()
        XCTAssertEqual(support.features["mcpConfigurationImport"]?.state, .available)

        let codex = Data(#"""
        [mcp_servers."Fixture Tools"]
        url = "HTTPS://TOOLS.EXAMPLE.TEST:443/foo/../mcp"
        http_headers = { Authorization = "fixture-local-only" }
        [mcp_servers.desktop]
        command = "/fixture/never-start"
        """#.utf8)
        let candidates = try await client.previewMCPConfiguration(from: codex, format: .codex)
        XCTAssertEqual(candidates.map(\.name), ["Fixture Tools", "desktop"])
        XCTAssertEqual(candidates.map(\.status), [.available, .desktopProcess])
        let server = try XCTUnwrap(candidates[0].acpMCPServer())
        XCTAssertEqual(server["url"]?.string, "https://tools.example.test/mcp")
        XCTAssertEqual(server["type"]?.string, "http")
        XCTAssertEqual(server["headers"]?.array, [])
        XCTAssertNil(server["_meta"])
        let onDemand = try XCTUnwrap(candidates[0].acpMCPServer(toolLoading: .onDemand))
        XCTAssertEqual(onDemand["_meta"]?["com.deepseek.dsh-ios/toolLoading"], .string("on-demand"))
        XCTAssertEqual(onDemand["headers"], server["headers"])
        XCTAssertNil(candidates[1].acpMCPServer())
        XCTAssertNil(candidates[1].acpMCPServer(toolLoading: .onDemand))

        let claude = Data(#"""
        {"projects":{"/fixture/project":{"mcpServers":{"off":{"type":"http","url":"https://tools.example.test"}},
        "disabledMcpServers":["off"]}}}
        """#.utf8)
        let scoped = try await client.previewMCPConfiguration(from: claude, format: .claudeCode)
        XCTAssertEqual(scoped.first?.project, "/fixture/project")
        XCTAssertEqual(scoped.first?.status, .disabled)
        XCTAssertNil(scoped.first?.endpoint)
        do {
            _ = try await client.previewMCPConfiguration(from: Data([0xff]), format: .claudeCode)
            XCTFail("Invalid UTF-8 reached the parser")
        } catch DSHMCPConfigurationError.invalidEncoding {}
        try await client.call("shutdown")
    }

    @MainActor
    func testInvalidNodeExecutableIsReported() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = directory.appendingPathComponent("engine.mjs")
        try Data().write(to: engine)
        let node = directory.appendingPathComponent("missing-node")
        let runtime = DSHEmbeddedRuntime(engineScript: engine, dataDirectory: directory, nodeExecutable: node)
        do {
            _ = try await runtime.start()
            XCTFail("Unavailable Node failed to stop startup")
        } catch DSHLaunchError.missingNodeExecutable {}
    }

    private func nodeExecutable() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["DSH_TEST_MACOS_NODE"] else {
            throw XCTSkip("Set DSH_TEST_MACOS_NODE to verify the pinned desktop runtime")
        }
        return URL(fileURLWithPath: path)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func waitForFile(_ url: URL) async throws {
        for _ in 0..<50 {
            if FileManager.default.fileExists(atPath: url.path) { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("The worker did not write \(url.lastPathComponent)")
    }
}
#endif
