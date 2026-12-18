#if os(iOS)
import DSHMath
import SwiftMath
import UIKit

/// A single LaTeX formula. Retain the renderer while displaying its view.
@MainActor
public final class DSHNativeMathFormula {
    public enum Backend: String, Sendable { case swiftMath, kaTeX }
    public enum Mode: Sendable { case inline, display }

    public static let swiftMathVersion = "1.7.3"
    public static var licenseDirectory: URL { Bundle.module.bundleURL.appendingPathComponent("Licenses") }

    public let backend: Backend
    public let view: UIView
    private let fallback: DSHMathRenderer?

    /// LaTeX is supplied without surrounding delimiters. `nativePointSize` controls the native label.
    public init(_ latex: String, mode: Mode = .display, nativePointSize: CGFloat = 24) {
        if Self.canTryNative(latex) {
            let label = MTMathUILabel()
            label.displayErrorInline = false
            label.latex = latex
            if label.error == nil, let list = label.mathList, !list.atoms.isEmpty {
                label.labelMode = mode == .inline ? .text : .display
                label.fontSize = nativePointSize.isFinite ? min(max(nativePointSize, 8), 96) : 24
                label.textColor = .label
                label.backgroundColor = .clear
                label.isOpaque = false
                label.isAccessibilityElement = true
                label.accessibilityLabel = latex
                label.accessibilityTraits = .staticText
                view = label
                backend = .swiftMath
                fallback = nil
                return
            }
        }
        let renderer = DSHMathRenderer()
        view = renderer.webView
        backend = .kaTeX
        fallback = renderer
        renderer.displayFormula(latex, displayMode: mode == .display)
    }

    private static func canTryNative(_ latex: String) -> Bool {
        guard (1...1024).contains(latex.utf8.count) else { return false }
        var braceDepth = 0
        var escapeCount = 0
        var escaped = false
        for character in latex {
            // SwiftMath can silently skip unsupported characters in an otherwise valid expression.
            if !character.isASCII, !character.isWhitespace {
                guard character.unicodeScalars.count == 1, MTMathAtomFactory.atom(forCharacter: character) != nil else {
                    return false
                }
            }
            if escaped {
                escaped = false
                continue
            }
            switch character {
            case "\\":
                escaped = true
                escapeCount += 1
                if escapeCount > 96 { return false }
            case "{":
                braceDepth += 1
                if braceDepth > 20 { return false }
            case "}":
                braceDepth -= 1
                if braceDepth < 0 { return false }
            case "$", "%", "#", "~":
                return false
            default:
                if character.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 9 && $0.value != 10 && $0.value != 13 }) {
                    return false
                }
            }
        }
        return braceDepth == 0 && !escaped
    }
}
#endif
