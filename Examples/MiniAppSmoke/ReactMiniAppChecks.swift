import DSHRuntime
import Foundation
import WebKit

@MainActor
enum ReactMiniAppChecks {
    static func run(id: String, store: DSHMiniAppStore, port: Int,
                    show: (DSHMiniAppViewer) -> Void) async throws -> [String: Bool] {
        let assets = Bundle.main.bundleURL.appendingPathComponent("ReactMiniAppAssets")
        let compiler = try DSHMiniAppCompiler(assetsDirectory: assets)
        let source = fixture(id: id, port: port)
        let archive = try JSONEncoder().encode(source)
        let package = try await compiler.compile(DSHMiniAppSourcePackage(archive: archive))
        let route = try await store.install(package)
        let viewer = try await DSHMiniAppViewer.open(route, store: store)
        show(viewer)
        let rendered = try await ready("""
            document.getElementById('label')?.textContent === '本地 React 7' &&
            document.getElementById('root').dataset.version === '18.3.1' &&
            getComputedStyle(document.getElementById('label')).color === 'rgb(33, 22, 11)' &&
            document.body.dataset.scheduled === 'yes'
            """, in: viewer.webView)
        _ = try await viewer.webView.evaluateJavaScript("document.getElementById('counter').click(); true")
        let eventDelivered = try await ready("document.getElementById('label')?.textContent === '本地 React 8'", in: viewer.webView)
        let isolated = try await ready("""
            document.body.dataset.fetch === 'blocked' && document.body.dataset.image === 'blocked' &&
            typeof WebTransport === 'undefined' && typeof Worker === 'undefined' &&
            typeof DSHMiniAppLibraries === 'undefined' && typeof DSHMiniAppTransform === 'undefined'
            """, in: viewer.webView)

        let external = await rejects(compiler, id: id, code: "import 'http://127.0.0.1:\(port)/module';",
                                     caseMatches: { if case .unresolvedImport = $0 { return true }; return false })
        let escapesRoot = await rejects(compiler, id: id, code: "import '../../outside.ts';",
                                        caseMatches: { if case .unresolvedImport = $0 { return true }; return false })
        let packageOnly = await rejects(compiler, id: id, code: "import 'node:fs';",
                                        caseMatches: { if case .unresolvedImport = $0 { return true }; return false })
        let syntaxAndDynamic = [
            "import('./another.ts');",
            "const moduleName = 'react'; require(moduleName);",
            "const incomplete = <div>",
        ]
        var badSource = true
        for code in syntaxAndDynamic {
            badSource = await rejects(compiler, id: id, code: code,
                                      caseMatches: { if case .transformFailed = $0 { return true }; return false }) && badSource
        }
        let noSourceOrCompiler = package.assets.keys.sorted() == ["__dsh_react.js", "assets/page.css", "index.html"]
        let installedUnchanged = try await store.open(route) == package
        let invalidAssetRejected = try rejectTamperedCompiler(in: assets)
        try await store.remove(route)
        return [
            "reactJSXTSXAndTypedModule": rendered,
            "reactHooksReceiveDOMEvent": eventDelivered,
            "reactOfflineViewer": isolated,
            "reactBodyCompiledWithoutEvaluation": rendered && noSourceOrCompiler,
            "reactStaticImportLimits": external && escapesRoot && packageOnly,
            "reactRejectsDynamicImportsAndInvalidSyntax": badSource,
            "reactInvalidSourcePreservesInstalledVersion": installedUnchanged,
            "reactTamperedCompilerRejected": invalidAssetRejected,
        ]
    }

    private static func fixture(id: String, port: Int) -> DSHMiniAppSourcePackage {
        let baseURL = "http://127.0.0.1:\(port)"
        return DSHMiniAppSourcePackage(
            manifest: .init(id: id, name: "React Mini App", version: 1),
            entryModule: "src/main.tsx",
            modules: [
                "src/main.tsx": """
                import React, { useState } from 'react';
                import { createRoot } from 'react-dom/client';
                import { unstable_NormalPriority, unstable_scheduleCallback } from 'scheduler';
                import { Label } from "./label.jsx";
                import { initial } from "../config.ts";
                if (typeof document === 'undefined') throw new Error('Input was evaluated during transform');
                function App() {
                    const [count, setCount] = useState<number>(initial);
                    return <button id="counter" onClick={() => setCount(value => value + 1)}>
                     <Label count={count} />
                    </button>;
                }
                const root = document.getElementById('root')!;
                root.dataset.version = React.version;
                createRoot(root).render(<App />);
                unstable_scheduleCallback(unstable_NormalPriority, () => document.body.dataset.scheduled = 'yes');
                fetch('\(baseURL)/react-fetch').then(
                  () => document.body.dataset.fetch = 'reached',
                  () => document.body.dataset.fetch = 'blocked');
                const image = new Image();
                image.onload = () => document.body.dataset.image = 'reached';
                image.onerror = () => document.body.dataset.image = 'blocked';
                image.src = '\(baseURL)/react-image';
                document.body.appendChild(image);
                """,
                "src/label.jsx": """
                export function Label({ count }) { return <span id="label">本地 React {count}</span>; }
                """,
                "config.ts": """
                type Settings = { count: number };
                const settings: Settings = { count: 7 };
                export const initial: number = settings.count;
                """,
            ],
            assets: ["assets/page.css": Data("#label { color: rgb(33, 22, 11); }".utf8)],
            stylesheet: "assets/page.css"
        )
    }

    private static func ready(_ expression: String, in webView: WKWebView) async throws -> Bool {
        for _ in 0..<35 {
            if (try? await webView.evaluateJavaScript(expression) as? Bool) == true { return true }
            try await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    private static func rejects(_ compiler: DSHMiniAppCompiler, id: String, code: String,
                                caseMatches: (DSHMiniAppCompilationError) -> Bool) async -> Bool {
        let source = DSHMiniAppSourcePackage(
            manifest: .init(id: id, name: "Invalid source", version: 2),
            entryModule: "src/index.tsx", modules: ["src/index.tsx": code]
        )
        do {
            _ = try await compiler.compile(source)
            return false
        } catch let error as DSHMiniAppCompilationError {
            return caseMatches(error)
        } catch {
            return false
        }
    }

    private static func rejectTamperedCompiler(in assets: URL) throws -> Bool {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let compiler = directory.appendingPathComponent("compiler.js")
        try Data("globalThis.DSHMiniAppTransform = {}".utf8).write(to: compiler)
        try FileManager.default.copyItem(at: assets.appendingPathComponent("react.js"), to: directory.appendingPathComponent("react.js"))
        do {
            _ = try DSHMiniAppCompiler(assetsDirectory: directory)
            return false
        } catch DSHMiniAppCompilationError.assetsUnavailable {
            return true
        }
    }
}
