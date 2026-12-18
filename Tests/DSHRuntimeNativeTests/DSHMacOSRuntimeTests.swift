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
