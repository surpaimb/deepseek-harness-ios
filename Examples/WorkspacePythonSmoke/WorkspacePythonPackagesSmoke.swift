import CryptoKit
import DSHRuntime
import SwiftUI

@main
struct WorkspacePythonPackagesSmoke: App {
    @State private var message = "Checking Python packages"

    var body: some Scene {
        WindowGroup {
            Text(message).padding().task {
                do {
                    try await verify()
                    message = "Workspace Python packages verified"
                } catch {
                    try? publish(["passed": false, "error": String(describing: error)])
                    message = "Workspace Python packages failed"
                }
            }
        }
    }

    private enum Check: String, Error {
        case inputs, visibilityBeforeInstall, nativeInstall, isolatedZipImport, differentAccount, differentWorkspace
        case approval, dispatch, reply, tamper, removal
        case localReview, localInstall, localScope, localImport, localReplacement, localDependency, localTamper, localRemoval
    }

    @MainActor
    private func verify() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let port = environment["DSH_PYTHON_PACKAGE_ENGINE_PORT"].flatMap(Int.init),
              let modelPort = environment["DSH_PYTHON_PACKAGE_MODEL_PORT"].flatMap(Int.init),
              let token = environment["DSH_PYTHON_PACKAGE_ENGINE_TOKEN"],
              let engineWorkspace = environment["DSH_PYTHON_PACKAGE_ENGINE_WORKSPACE"] else { throw Check.inputs }
        let workspace = try DSHWorkspace(id: "python-package-fixture")
        let account = "python-package-fixture"
        let packages = try DSHOfflinePythonPackages(accountID: account, workspaceID: workspace.rootURL.lastPathComponent)
        let wheels: DSHWorkspacePython.InstalledWheelProvider = { try await packages.workspaceWheels() }
        let source = """
        import sys
        try:
            import idna
        except ModuleNotFoundError:
            print('idna unavailable')
        else:
            print(idna.__version__, idna.encode(sys.stdin.read(), uts46=True).decode('ascii'))
        try:
            import wcwidth
        except ModuleNotFoundError:
            print('wcwidth unavailable')
        else:
            print(wcwidth.__version__, wcwidth.wcswidth('中文'))
        for package in ('idna', 'wcwidth'):
            path = f'/tmp/dsh-reviewed-{package}.whl'
            if path not in sys.path:
                continue
            try:
                with open(path, 'ab') as archive:
                    archive.write(b'invalid')
            except OSError:
                print(package, 'read-only')
        """
        try await workspace.write(Data(source.utf8), to: "convert.py")
        let script = try await DSHWorkspacePython.select("convert.py", in: workspace)
        let domain = "例子.测试"
        let absent = "idna unavailable\nwcwidth unavailable\n"
        let onlyWidth = "idna unavailable\n0.2.14 4\nwcwidth read-only\n"
        let onlyIDNA = "3.11 xn--fsqu00a.xn--0zwm56d\nwcwidth unavailable\nidna read-only\n"
        let expected = "3.11 xn--fsqu00a.xn--0zwm56d\n0.2.14 4\nidna read-only\nwcwidth read-only\n"

        let before = try await script.run(stdin: domain, installedWheels: wheels)
        guard before.exitCode == 0, before.stdout == absent else { throw Check.visibilityBeforeInstall }
        let installedWidth = try await packages.install("wcwidth")
        guard installedWidth.installed, installedWidth.pipVersion == "26.2.2", installedWidth.version == "0.2.14",
              installedWidth.entries.filter(\.installed).map(\.name) == ["wcwidth"] else { throw Check.nativeInstall }
        let width = try await script.run(stdin: domain, installedWheels: wheels)
        guard width.exitCode == 0, width.stdout == onlyWidth else { throw Check.isolatedZipImport }
        let installed = try await packages.install()
        guard installed.installed, installed.version == "3.11",
              Set(installed.entries.filter(\.installed).map(\.name)) == ["idna", "wcwidth"],
              try await packages.workspaceIDNAWheel() != nil else { throw Check.nativeInstall }
        let result = try await script.run(stdin: domain, installedWheels: wheels)
        guard result.exitCode == 0, result.stdout == expected else { throw Check.isolatedZipImport }

        let otherAccount = try DSHOfflinePythonPackages(accountID: "separate-account", workspaceID: workspace.rootURL.lastPathComponent)
        guard try await otherAccount.workspaceWheels().isEmpty else { throw Check.differentAccount }
        let otherWorkspace = try DSHOfflinePythonPackages(accountID: account, workspaceID: "separate-workspace")
        guard try await otherWorkspace.workspaceWheels().isEmpty else { throw Check.differentWorkspace }

        let dispatcher = DSHHostToolDispatcher(tools: [DSHWorkspacePython.selectedScriptTool(installedWheels: wheels) { script }])
        let client = try DSHClient(port: port, token: token)
        let model = DSHModelConfiguration(provider: "openai-compatible", model: "workspace-python-package-fixture",
                                          baseURL: URL(string: "http://127.0.0.1:\(modelPort)/v1"), apiKey: "local-python-package-fixture")
        try await client.initialize(workspace: URL(fileURLWithPath: engineWorkspace, isDirectory: true), model: model, tools: dispatcher.tools)
        try await turn(allowed: false, client: client, dispatcher: dispatcher)
        try await turn(allowed: true, client: client, dispatcher: dispatcher)

        let scope = try SHA256.hash(data: JSONEncoder().encode([account, workspace.rootURL.lastPathComponent]))
            .map { String(format: "%02x", $0) }.joined()
        let injected = URL.applicationSupportDirectory.appendingPathComponent("DSHOfflinePython/\(scope)/dependencies/wcwidth/unreviewed.py")
        try Data("raise RuntimeError('unreviewed')".utf8).write(to: injected, options: .atomic)
        do {
            _ = try await packages.workspaceWheels()
            throw Check.tamper
        } catch DSHOfflinePythonPackages.Failure.operationFailed(.failed, "Python error: ValueError\n") {}

        try await packages.remove("wcwidth")
        let remaining = try await script.run(stdin: domain, installedWheels: wheels)
        guard remaining.exitCode == 0, remaining.stdout == onlyIDNA else { throw Check.removal }
        try await packages.remove()
        let after = try await script.run(stdin: domain, installedWheels: wheels)
        guard after.exitCode == 0, after.stdout == absent else { throw Check.removal }
        try await verifyLocalWheel(in: workspace, packages: packages, otherAccount: otherAccount,
                                   otherWorkspace: otherWorkspace, scope: scope, wheels: wheels)
        try publish(["passed": true, "idna": "3.11", "wcwidth": "0.2.14", "devicePip": "26.2.2", "absentBeforeInstall": true,
                     "nativePython": installed.pythonVersion ?? "unavailable",
                     "readOnlyWorkspaceImport": true, "accountIsolation": true, "workspaceIsolation": true,
                     "dshApprovedAndDenied": true, "absentAfterRemoval": true,
                     "independentInstallAndRemoval": true, "tamperedInstallRejected": true,
                     "localWheelPipInstalled": true, "localWheelSnapshotRetained": true, "localWheelWorkspaceImport": true,
                     "localWheelScopeVerified": true, "localWheelReplacementRejected": true,
                     "localWheelUnresolvedDependencyRejected": true, "localWheelTamperRejected": true,
                     "localWheelRemoved": true])
    }

    @MainActor
    private func verifyLocalWheel(in workspace: DSHWorkspace, packages: DSHOfflinePythonPackages,
                                  otherAccount: DSHOfflinePythonPackages, otherWorkspace: DSHOfflinePythonPackages,
                                  scope: String, wheels: @escaping DSHWorkspacePython.InstalledWheelProvider) async throws {
        guard let resources = Bundle.main.resourceURL else { throw Check.localReview }
        let fixtures = resources.appendingPathComponent("LocalWheelFixtures", isDirectory: true)
        func source(_ version: String) -> URL { fixtures.appendingPathComponent("dsh_wheel_fixture-\(version)-py3-none-any.whl") }
        let file = URL.documentsDirectory.appendingPathComponent(source("1.0").lastPathComponent)
        let original = try Data(contentsOf: source("1.0"))
        try original.write(to: file, options: .atomic)
        let selected = try await packages.reviewWheel(from: file, in: workspace)
        guard selected.name == "dsh-wheel-fixture", selected.version == "1.0", selected.license == "MIT",
              selected.sha256 == SHA256.hash(data: original).map({ String(format: "%02x", $0) }).joined(),
              try await packages.catalog().entries.allSatisfy({ !$0.imported }) else { throw Check.localReview }
        do {
            _ = try await otherAccount.install(selected)
            throw Check.localScope
        } catch DSHOfflinePythonPackages.Failure.invalidScope {}
        // Replace the picker URL after review, so installation can only pass using the captured copy.
        try Data(contentsOf: source("2.0")).write(to: file, options: .atomic)
        let installed = try await packages.install(selected)
        let package = URL.applicationSupportDirectory
            .appendingPathComponent("DSHOfflinePython/\(scope)/local-wheels/dsh-wheel-fixture", isDirectory: true)
        let marker = package.appendingPathComponent("install/dsh_wheel_fixture-1.0.dist-info/INSTALLER")
        guard installed.pipVersion == "26.2.2", installed.entries.contains(where: { $0.imported && $0.installed && $0.version == "1.0" }),
              try String(contentsOf: marker, encoding: .utf8) == "pip\n",
              try await packages.workspaceWheels()["dsh-wheel-fixture"] == original else { throw Check.localInstall }
        let retry = try await packages.install(selected)
        guard retry.entries.filter({ $0.imported && $0.installed }).count == 1 else { throw Check.localInstall }
        guard try await otherAccount.workspaceWheels().isEmpty,
              try await otherWorkspace.workspaceWheels().isEmpty else { throw Check.localScope }

        try await workspace.write(Data("import dsh_wheel_fixture; print(dsh_wheel_fixture.label())".utf8), to: "local.py")
        let script = try await DSHWorkspacePython.select("local.py", in: workspace)
        let result = try await script.run(installedWheels: wheels)
        guard result.exitCode == 0, result.stdout == "local wheel 1.0\n" else { throw Check.localImport }

        let replacement = try await packages.reviewWheel(from: source("2.0"), in: workspace)
        do {
            _ = try await packages.install(replacement)
            throw Check.localReplacement
        } catch DSHOfflinePythonPackages.Failure.operationFailed {}
        do {
            _ = try await packages.reviewWheel(from: source("3.0"), in: workspace)
            throw Check.localDependency
        } catch DSHOfflinePythonPackages.Failure.operationFailed {}

        let archivedWheel = package.appendingPathComponent("source/\(selected.filename)")
        try Data(contentsOf: source("2.0")).write(to: archivedWheel, options: .atomic)
        do {
            _ = try await packages.workspaceWheels()
            throw Check.localTamper
        } catch DSHOfflinePythonPackages.Failure.operationFailed {}
        guard try await packages.catalog().entries.contains(where: { $0.name == selected.name && $0.imported && !$0.verified })
        else { throw Check.localTamper }
        let removed = try await packages.remove(selected.name)
        let after = try await script.run(installedWheels: wheels)
        guard removed.entries.allSatisfy({ !$0.imported }), try await packages.workspaceWheels().isEmpty,
              after.exitCode == 1, after.stderr.contains("ModuleNotFoundError") else { throw Check.localRemoval }
    }

    @MainActor
    private func turn(allowed: Bool, client: DSHClient, dispatcher: DSHHostToolDispatcher) async throws {
        let session = try await client.createSession()
        let events = try await client.events()
        let marker = allowed ? "approved" : "denied"
        try await client.prompt("workspace package fixture \(marker)", sessionID: session)
        var asked = false
        var executed = false
        var reply = ""
        for try await event in events where event.sessionID == session {
            switch event.method {
            case "approval/request":
                guard !asked, event.params?["toolName"]?.string == "host_workspace_python_script", let id = event.id else { throw Check.approval }
                asked = true
                try await client.approve(requestID: id, decision: allowed ? .allowOnce : .reject)
            case "tool/execute":
                guard asked, allowed, !executed else { throw Check.dispatch }
                executed = dispatcher.handle(event, client: client)
            case "session.assistant-stream": reply += event.params?["frame"]?["chunk"]?["text"]?.string ?? ""
            case "session.event" where event.params?["event"]?["type"]?.string == "turn/end":
                guard asked, executed == allowed, reply.contains("verified \(marker)") else { throw Check.reply }
                return
            default: break
            }
        }
        throw Check.reply
    }

    private func publish(_ result: [String: Any]) throws {
        let file = URL.documentsDirectory.appendingPathComponent("workspace-python-package-report.json")
        try JSONSerialization.data(withJSONObject: result, options: .sortedKeys).write(to: file, options: .atomic)
    }
}
