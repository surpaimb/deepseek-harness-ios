import DSHMath
import DSHNativeMath
import SwiftUI
import WebKit

@main
struct NativeMathSmokeApp: App {
    @State private var formula = DSHNativeMathFormula(#"\frac{1}{2}+x^2"#)
    @State private var status: String?

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 12) {
                FormulaPreview(formula: formula).frame(width: 240, height: 100)
                if let status { Text(status).accessibilityAddTraits(.updatesFrequently) }
            }
            .task { await smokeIfRequested() }
        }
    }

    @MainActor
    private func smokeIfRequested() async {
        guard let nonce = ProcessInfo.processInfo.environment["DSH_NATIVE_MATH_RUN_ID"].flatMap(UUID.init(uuidString:)) else { return }
        let report = await MathFixture.check(formula)
        status = report.passed ? "Formula rendering verified" : "Formula rendering check failed"
        let destination = URL.documentsDirectory.appendingPathComponent("native-math-\(nonce.uuidString).json")
        try? JSONEncoder().encode(report).write(to: destination, options: .atomic)
    }
}

private struct FormulaPreview: UIViewRepresentable {
    let formula: DSHNativeMathFormula

    func makeUIView(context: Context) -> UIView { formula.view }
    func updateUIView(_ view: UIView, context: Context) {}
}

@MainActor
private enum MathFixture {
    struct Report: Codable {
        let passed: Bool
        let checks: [String: Bool]
        let swiftMathVersion: String
    }

    static func check(_ formula: DSHNativeMathFormula) async -> Report {
        let boxed = DSHNativeMathFormula(#"\boxed{x^2}"#)
        let arrow = DSHNativeMathFormula(#"A\xrightarrow{test}B"#)
        let chinese = DSHNativeMathFormula(#"\text{中文}+1"#, mode: .inline)
        let external = DSHNativeMathFormula(#"\href{https://example.invalid/test}{x}"#)
        let inline = DSHNativeMathFormula(#"\sqrt{x}+3"#, mode: .inline)
        let transcript = DSHMathRenderer()
        transcript.display(#"Literal `$code$` and \(x^2\). <img src='https://example.invalid/test'>"#)
        var checks = [
            "nativeDisplay": formula.backend == .swiftMath && drawsVisibleGlyphs(formula.view),
            "nativeInline": inline.backend == .swiftMath && drawsVisibleGlyphs(inline.view),
            "nativeAccessibility": formula.view.isAccessibilityElement && formula.view.accessibilityLabel == #"\frac{1}{2}+x^2"#,
            "noticesBundled": FileManager.default.fileExists(atPath: DSHNativeMathFormula.licenseDirectory.appendingPathComponent("Font-Notices.txt").path),
        ]
        checks["boxedFallback"] = await matchesFormula(boxed, marker: "boxed", display: true)
        checks["arrowFallback"] = await matchesFormula(arrow, marker: "xrightarrow", display: true)
        checks["chineseFallback"] = await matchesFormula(chinese, marker: "中文", display: false)
        if external.backend == .kaTeX, let webView = external.view as? WKWebView {
            checks["fallbackRejectsLink"] = await waitForWebCheck(webView, script: """
                document.getElementById('reply')?.textContent.includes('example.invalid') && !document.querySelector('a[href]')
                """)
        } else {
            checks["fallbackRejectsLink"] = false
        }
        checks["replyRenderingRegression"] = await waitForWebCheck(transcript.webView, script: """
            !!document.querySelector('#reply .katex math') && document.querySelector('#reply code')?.textContent === '`$code$`' &&
                !document.querySelector('#reply code .katex, #reply img') && document.getElementById('reply')?.textContent.includes('<img')
            """)
        return Report(passed: checks.values.allSatisfy { $0 }, checks: checks, swiftMathVersion: DSHNativeMathFormula.swiftMathVersion)
    }

    private static func drawsVisibleGlyphs(_ view: UIView) -> Bool {
        let size = view.intrinsicContentSize
        guard (1...600).contains(size.width), (1...200).contains(size.height) else { return false }
        let width = Int(ceil(size.width)) + 6
        let height = Int(ceil(size.height)) + 6
        view.bounds.size = CGSize(width: width, height: height)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        var bytes = [UInt8](repeating: 0, count: 4 * width * height)
        let rendered = bytes.withUnsafeMutableBytes { backing -> Bool in
            guard let context = CGContext(data: backing.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            view.layer.render(in: context)
            return true
        }
        guard rendered else { return false }
        let visiblePixels = stride(from: 3, to: bytes.count, by: 4).count(where: { bytes[$0] > 64 })
        return visiblePixels > 20 && visiblePixels < width * height / 2
    }

    private static func matchesFormula(_ formula: DSHNativeMathFormula, marker: String, display: Bool) async -> Bool {
        guard formula.backend == .kaTeX, let webView = formula.view as? WKWebView else { return false }
        return await waitForWebCheck(webView, script: """
            window.katex?.version === '0.18.7' && document.querySelector('#reply math annotation')?.textContent.includes('\(marker)') &&
                !!document.querySelector('#reply .katex-display') === \(display)
            """)
    }

    private static func waitForWebCheck(_ view: WKWebView, script: String) async -> Bool {
        for _ in 0..<40 {
            if (try? await view.evaluateJavaScript(script)) as? Bool == true { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }
}
