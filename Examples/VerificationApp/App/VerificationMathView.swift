import DSHMath
import SwiftUI

#if canImport(DSHNativeMath)
import DSHNativeMath

@MainActor
struct VerificationMathView: View {
    private let reply: String
    private let formulas: [Formula]
    @State private var showingFormulas: Bool

    init(_ reply: String) {
        self.reply = reply
        let formulas = Formula.extract(from: reply)
        self.formulas = formulas
        _showingFormulas = State(initialValue: !formulas.isEmpty)
    }

    var body: some View {
        VStack(spacing: 8) {
            if !formulas.isEmpty {
                Picker("显示方式", selection: $showingFormulas) {
                    Text("公式").tag(true)
                    Text("回复").tag(false)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
            }
            if showingFormulas {
                ScrollView {
                    LazyVStack(spacing: 16) {
                        ForEach(formulas) { formula in
                            FormulaLabel(formula: formula)
                                .frame(minHeight: formula.display ? 90 : 52)
                                .padding(.horizontal)
                        }
                    }
                    .padding(.vertical, 12)
                }
                .accessibilityIdentifier("dsh.verification.native-formulas")
            } else {
                DSHMathReply(reply)
            }
        }
    }

    struct Formula: Identifiable {
        let id: Int
        let latex: String
        let display: Bool

        static func extract(from reply: String) -> [Self] {
            let bounded = String(decoding: reply.utf8.prefix(64 * 1024), as: UTF8.self)
            // Match code before formulas so backtick literals never reach SwiftMath.
            let pattern = #"(?s)```.*?(?:```|\z)|`[^`\n]*`|(?<!\\)\\\[(.+?)\\\]|(?<!\\)\\\((.+?)\\\)|(?<!\\)\$\$(.+?)\$\$|(?<![\\$])\$(?!\$)([^$\n]+?)(?<!\\)\$(?!\$)"#
            guard let parser = try? NSRegularExpression(pattern: pattern) else { return [] }
            let matches = parser.matches(in: bounded, range: NSRange(bounded.startIndex..., in: bounded))
            return matches.lazy.compactMap { match -> Self? in
                for group in 1..<match.numberOfRanges {
                    guard let range = Range(match.range(at: group), in: bounded) else { continue }
                    return Self(id: match.range.location, latex: String(bounded[range]), display: group == 1 || group == 3)
                }
                return nil
            }.prefix(24).map { $0 }
        }
    }

    private struct FormulaLabel: UIViewRepresentable {
        let formula: Formula

        func makeCoordinator() -> DSHNativeMathFormula {
            DSHNativeMathFormula(formula.latex, mode: formula.display ? .display : .inline)
        }

        func makeUIView(context: Context) -> UIView { context.coordinator.view }
        func updateUIView(_ view: UIView, context: Context) {}

        func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIView, context: Context) -> CGSize? {
            guard context.coordinator.backend == .swiftMath else { return nil }
            let intrinsic = uiView.intrinsicContentSize
            return CGSize(width: proposal.width ?? max(0, intrinsic.width), height: max(0, intrinsic.height) + 16)
        }
    }
}
#else
struct VerificationMathView: View {
    let reply: String
    init(_ reply: String) { self.reply = reply }
    var body: some View { DSHMathReply(reply) }
}
#endif
