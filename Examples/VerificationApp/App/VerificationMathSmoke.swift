#if DEBUG && targetEnvironment(simulator)
import DSHMath
import Foundation
import WebKit

@MainActor
enum VerificationMathSmoke {
    private struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        var error: String? = nil
    }

    static func runIfRequested() async {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "--dsh-math-smoke"),
              let run = arguments.dropFirst(flag + 1).first.flatMap(UUID.init(uuidString:)) else { return }
        let report: Report
        do {
            let checks = try await exercise()
            report = Report(passed: checks.values.allSatisfy { $0 }, checks: checks)
        } catch {
            let details = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String
            report = Report(passed: false, checks: [:], error: details ?? error.localizedDescription)
        }
        let output = URL.documentsDirectory.appendingPathComponent("DSHMath-\(run.uuidString).json")
        try? JSONEncoder().encode(report).write(to: output, options: .atomic)
    }

    private static func exercise() async throws -> [String: Bool] {
        let renderer = DSHMathRenderer()
        renderer.display(#"""
        Chinese 公式 \(\boxed{x^2}\) and $y$.
        Define a macro inline $\gdef\dshunit{37}$.
        $$
        A \xrightarrow{\text{中文}} B + \dshunit \gdef\dshweight{42}
        $$
        Reuse the display definition inline $2+\dshweight$.
        `$inline_code$`
        ```swift
        let code = "$fenced_code$"
        ```
        <img id="untrusted" src="https://example.invalid/fixture">
        LIMIT \(\href{https://example.invalid/fixture}{outside}\)
        Pricing is $20.00 to $33.50. Solve $x+1$ or $2$.
        A single amount is $8.75. Then solve $z+3$.
        Pending formula: $y+1
        END-OF-REPLY
        """#)
        let page = renderer.webView
        for _ in 0..<70 {
            if (try? await page.evaluateJavaScript("document.getElementById('reply')?.textContent.includes('END-OF-REPLY')")) as? Bool == true {
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let result = try await page.callAsyncJavaScript("""
            const root = document.getElementById('reply');
            if (!root) throw new Error(`Math document unavailable at ${document.URL}`);
            const results = [...root.querySelectorAll('.katex .katex-mathml math')];
            const lastFormulas = results.slice(-3).map(math => math.querySelector('annotation')?.textContent);
            const inlineMacro = results.find(math => math.querySelector('annotation')?.textContent === '2+\\\\dshweight');
            let fontLoaded = false;
            try { fontLoaded = (await document.fonts.load('16px KaTeX_Main')).some(font => font.status === 'loaded'); }
            catch (_) {}
            return {
                pinnedVersion: window.katex?.version === '0.18.7',
                inlineAndBlock: results.length >= 3 && !!root.querySelector('.katex-display math'),
                ChineseAndMacros: results.some(math => math.textContent.includes('中文') && math.textContent.includes('xrightarrow')) &&
                    results.some(math => math.textContent.includes('boxed')),
                codeLiteral: root.querySelector('code')?.textContent === '`$inline_code$`' &&
                    root.querySelector('pre')?.textContent.includes('$fenced_code$') && !root.querySelector('code .katex, pre .katex'),
                HTMLLiteral: root.textContent.includes('<img id="untrusted"') && !root.querySelector('img'),
                networkLinksDisabled: !root.querySelector('a[href]'),
                offlineFont: fontLoaded,
                currencyLiteral: root.textContent.includes('Pricing is $20.00 to $33.50.'),
                mixedCurrencyAndMath: root.textContent.includes('A single amount is $8.75.') &&
                    lastFormulas.join(',') === 'x+1,2,z+3',
                incompleteMathLiteral: root.textContent.includes('Pending formula: $y+1'),
                replyLocalMacrosInSourceOrder: root.querySelector('.katex-display .katex-html')?.textContent.includes('37') === true &&
                    inlineMacro?.closest('.katex')?.querySelector('.katex-html')?.textContent.includes('42') === true,
            };
            """, arguments: [:], in: nil, contentWorld: .page)
        guard let checks = result as? [String: Bool], checks.count == 11 else { throw CocoaError(.coderReadCorrupt) }
        return checks
    }
}
#endif
