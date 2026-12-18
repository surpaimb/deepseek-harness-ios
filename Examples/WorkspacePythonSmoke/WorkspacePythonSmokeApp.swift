import DSHRuntime
import SwiftUI

@main
struct WorkspacePythonSmokeApp: App {
    @State private var summary = "Checking workspace Python"
    @State private var interactiveWorkspace: DSHWorkspace?
    @State private var showPython = false

    var body: some Scene {
        WindowGroup {
            Group {
                if let interactiveWorkspace {
                    Button("Python", systemImage: "terminal") { showPython = true }
                        .sheet(isPresented: $showPython) { DSHWorkspacePythonSheet(workspace: interactiveWorkspace) }
                } else {
                    Text(summary)
                }
            }
            .task {
                if ProcessInfo.processInfo.environment["DSH_WORKSPACE_PYTHON_SMOKE_ID"] != nil {
                    await run()
                } else {
                    interactiveWorkspace = try? DSHWorkspace(id: "workspace-python-example")
                }
            }
        }
    }

    private struct Failed: Error { let check: String }

    private func require(_ condition: Bool, _ check: String) throws {
        guard condition else { throw Failed(check: check) }
    }

    @MainActor
    private func run() async {
        guard let value = ProcessInfo.processInfo.environment["DSH_WORKSPACE_PYTHON_SMOKE_ID"],
              let runID = UUID(uuidString: value) else { return }
        let report: [String: Any]
        do {
            report = try await verify(runID)
            summary = "Workspace Python verified"
        } catch {
            report = ["passed": false, "error": String(describing: error)]
            summary = "Workspace Python verification failed"
        }
        let path = URL.documentsDirectory.appendingPathComponent("workspace-python-\(runID.uuidString).json")
        try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: path, options: .atomic)
    }

    @MainActor
    private func verify(_ runID: UUID) async throws -> [String: Any] {
        let workspace = try DSHWorkspace(id: ".workspace-python-\(runID.uuidString)")
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        try await workspace.write(Data("synthetic-private-value".utf8), to: "private.txt")

        let documents = URL.temporaryDirectory.appendingPathComponent("script-import-\(runID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: documents) }
        let picked = documents.appendingPathComponent("picked.py")
        let pickedSource = Data("print('from Files')\n".utf8)
        try pickedSource.write(to: picked, options: [.atomic])
        let copied = try await DSHWorkspacePython.importFile(from: picked, into: workspace)
        let copiedSource = try await workspace.read(copied.path)
        try require(copied.filename == "picked.py" && copied.path.hasPrefix("python-scripts/") && copiedSource == pickedSource,
                    "Selected file import preserves source into this workspace")
        let invalidPicked = documents.appendingPathComponent("invalid.py")
        try Data([255, 254]).write(to: invalidPicked, options: [.atomic])
        do {
            _ = try await DSHWorkspacePython.importFile(from: invalidPicked, into: workspace)
            throw Failed(check: "Invalid source imported")
        } catch DSHWorkspacePython.PythonError.invalidScript {}
        let imported = try await workspace.list("python-scripts")
        try require(imported.count == 1, "Invalid source leaves no workspace file")

        func select(_ name: String, _ source: String) async throws -> DSHWorkspacePython {
            try await workspace.write(Data(source.utf8), to: name)
            return try await DSHWorkspacePython.select(name, in: workspace)
        }

        let calculate = try await select("calculate.py", """
        import csv, sys
        from decimal import Decimal
        print(sys.implementation.name, sys.version.split()[0])
        rows = csv.reader(sys.stdin)
        print(sys.argv[1], sum(Decimal(value) for _, value in rows))
        print('本地标准错误', file=sys.stderr)
        """)
        try await workspace.write(Data("raise AssertionError('replacement ran')".utf8), to: "calculate.py", replaceExisting: true)
        let calculation = try await calculate.run(stdin: "甲,1.25\n乙,2.75\n", arguments: ["合计"])
        try require(calculation.status == .exited && calculation.exitCode == 0 &&
                    calculation.stdout == "cpython 3.14.2\n合计 4.00\n" && calculation.stderr == "本地标准错误\n",
                    "Same selected source snapshot, CPython and stdlib: \(calculation)")

        let isolation = try await select("isolation.py", """
        import os, sys
        for candidate in ('private.txt', sys.stdin.read()):
            try:
                open(candidate).read()
                raise AssertionError('unexpected host file access')
            except FileNotFoundError:
                print('host file unavailable')
        try:
            from js import fetch
            raise AssertionError('unexpected JS fetch capability')
        except ImportError:
            print('JS fetch unavailable')
        try:
            open('/tmp/python-created.txt', 'w').write('synthetic change')
            raise AssertionError('unexpected writable virtual filesystem')
        except OSError:
            print('virtual file write denied')
        print('environment credentials unavailable', not any('TOKEN' in key or 'API_KEY' in key for key in os.environ))
        """)
        let isolated = try await isolation.run(stdin: workspace.rootURL.appendingPathComponent("private.txt").path)
        try require(isolated.status == .exited && isolated.exitCode == 0 && isolated.stdout ==
                    "host file unavailable\nhost file unavailable\nJS fetch unavailable\nvirtual file write denied\nenvironment credentials unavailable True\n",
                    "File, JavaScript and environment isolation: \(isolated)")

        let output = try await select("output.py", """
        import sys
        sys.stdout.write('x' * 9000)
        sys.stderr.buffer.write(b'\\xff' * 9000)
        raise SystemExit(7)
        """)
        let bounded = try await output.run()
        try require(bounded.status == .exited && bounded.exitCode == 7 && bounded.stdout.utf8.count == 8192 &&
                    bounded.stderr.utf8.count <= 8192 && !bounded.stderr.isEmpty && bounded.stdoutTruncated && bounded.stderrTruncated,
                    "Independent output bounds, invalid UTF-8 and exit code")

        let invalid = try await select("syntax.py", "if (!)")
        let syntax = try await invalid.run()
        try require(syntax.status == .exited && syntax.exitCode == 1 && syntax.stderr.contains("SyntaxError") &&
                    !syntax.stderr.contains(workspace.rootURL.path), "Safe syntax error")
        do {
            _ = try await DSHWorkspacePython.select("../calculate.py", in: workspace)
            throw Failed(check: "Traversal escaped host selection")
        } catch is DSHWorkspaceError {}

        let allocation = try await select("allocation.py", """
        try:
            bytearray(160 * 1024 * 1024)
            raise AssertionError('unexpected large allocation')
        except MemoryError:
            print('linear memory capped')
        """)
        let memory = try await allocation.run()
        try require(memory.status == .exited && memory.exitCode == 0 && memory.stdout == "linear memory capped\n",
                    "WebAssembly memory cap: \(memory)")

        let loop = try await select("loop.py", "while True:\n    pass\n")
        let timed = try await loop.run(timeout: 4)
        try require(timed.status == .timedOut, "Infinite Python deadline: \(timed)")
        let cancelled = Task { try await loop.run() }
        try await Task.sleep(for: .milliseconds(1_500))
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            throw Failed(check: "Python cancellation accepted an output")
        } catch is CancellationError {}
        let fresh = try await calculate.run(stdin: "fresh,2.00\n", arguments: ["后续"])
        try require(fresh.exitCode == 0 && fresh.stdout.hasSuffix("后续 2.00\n"), "Fresh runtime after timeout and cancel")

        return ["passed": true, "cpython": "3.14.2", "stdlib": true, "filesImport": true, "selectedSnapshot": true, "offlineIsolation": true,
                "boundedOutput": true, "boundedMemory": true, "syntaxError": true, "deadline": true, "cancelled": true,
                "freshRuntime": true]
    }
}
