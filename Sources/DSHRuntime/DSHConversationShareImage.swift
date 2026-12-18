#if os(iOS) || os(macOS)
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct DSHConversationShareMessage: Sendable, Equatable {
    public enum Role: Sendable, Equatable { case user, assistant }

    public let role: Role
    public let text: String

    public init(role: Role, text: String) {
        self.role = role
        self.text = text
    }
}

public struct DSHConversationShareTurn: Sendable, Equatable, Identifiable {
    public let id: String
    public let messages: [DSHConversationShareMessage]

    public init(id: String, messages: [DSHConversationShareMessage]) {
        self.id = id
        self.messages = messages
    }
}

public enum DSHConversationShareImageError: Error, LocalizedError, Equatable {
    case invalidSelection
    case contentTooLarge
    case cannotRender

    public var errorDescription: String? {
        switch self {
        case .invalidSelection: return "Choose existing conversation turns with visible messages."
        case .contentTooLarge: return "Choose fewer or shorter turns for this image."
        case .cannotRender: return "The conversation image could not be rendered."
        }
    }
}

/// A snapshot containing only the selected, scrubbed display text.
public struct DSHConversationSharePreview: Sendable {
    public let turns: [DSHConversationShareTurn]
    public let redactionCount: Int

    fileprivate init(turns: [DSHConversationShareTurn], redactionCount: Int) {
        self.turns = turns
        self.redactionCount = redactionCount
    }

    /// Renders locally without accessing session storage, credentials, or the network.
    public func png() throws -> Data {
        try DSHConversationShareImage.render(turns)
    }
}

public enum DSHConversationShareImage {
    public static let maximumSelectedTurns = 12
    private static let maximumSelectedMessages = 36
    private static let maximumRawTextBytes = 1024 * 1024
    private static let maximumSanitizedTextBytes = 24 * 1024
    private static let width = 900
    private static let maximumHeight = 10_000

    /// Prepare text from one host-scoped conversation in display order. Supply user and assistant display text only.
    /// Common credential patterns and inline data URIs are masked on a best-effort basis. Review before sharing.
    public static func prepare(turns: [DSHConversationShareTurn], selectedTurnIDs: Set<String>) throws -> DSHConversationSharePreview {
        guard (1...maximumSelectedTurns).contains(selectedTurnIDs.count),
              selectedTurnIDs.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 160 }) else {
            throw DSHConversationShareImageError.invalidSelection
        }
        var seen: Set<String> = []
        var rawBytes = 0
        var sanitizedBytes = 0
        var messageCount = 0
        var redactionCount = 0
        var selected: [DSHConversationShareTurn] = []
        for turn in turns where selectedTurnIDs.contains(turn.id) {
            try Task.checkCancellation()
            guard seen.insert(turn.id).inserted, !turn.messages.isEmpty else {
                throw DSHConversationShareImageError.invalidSelection
            }
            guard turn.messages.count <= maximumSelectedMessages - messageCount else {
                throw DSHConversationShareImageError.contentTooLarge
            }
            messageCount += turn.messages.count
            let messages = try turn.messages.map { message in
                try Task.checkCancellation()
                let size = message.text.utf8.count
                guard size <= maximumRawTextBytes - rawBytes else { throw DSHConversationShareImageError.contentTooLarge }
                rawBytes += size
                let (text, count) = try scrub(message.text)
                sanitizedBytes += text.utf8.count
                guard sanitizedBytes <= maximumSanitizedTextBytes else {
                    throw DSHConversationShareImageError.contentTooLarge
                }
                redactionCount += count
                return DSHConversationShareMessage(role: message.role, text: text)
            }
            guard messages.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw DSHConversationShareImageError.invalidSelection
            }
            selected.append(.init(id: turn.id, messages: messages))
        }
        guard seen == selectedTurnIDs else { throw DSHConversationShareImageError.invalidSelection }
        return .init(turns: selected, redactionCount: redactionCount)
    }

    /// Mask one display string before truncating it for a selection card.
    public static func redactedDisplayText(_ text: String) throws -> String {
        guard text.utf8.count <= maximumRawTextBytes else { throw DSHConversationShareImageError.contentTooLarge }
        return try scrub(text).0
    }

    private static let redactionRules = Result {
        let fields = #"x[\s_-]*api[\s_-]*key|x[\s_-]*auth[\s_-]*token|api[\s_-]*key|access[\s_-]*token|refresh[\s_-]*token|auth[\s_-]*token|session[\s_-]*(?:token|cookie)|client[\s_-]*secret|secret[\s_-]*access[\s_-]*key|access[\s_-]*key[\s_-]*(?:id|secret)|private[\s_-]*key|signing[\s_-]*key|token"#
        let quoted = #""(?:\\[^\r\n]|[^"\\\r\n])*"|'(?:\\[^\r\n]|[^'\\\r\n])*'|\x60[^\x60\r\n]*\x60"#
        let separator = #"[ \t"'\x60*_]*(?:[\]\)][ \t]*)?[:=][ \t]*)(?:[*_]{2,3}[ \t]*)?"#
        let credentialField = #"(?i)(?<![A-Za-z0-9])((?:"# + fields
            + ")" + separator + "(?:" + quoted + #"|["'\x60][^\r\n]*|[^\s"'\x60,\[\]&;{}<>]+)"#
        let longField = #"(?i)(?<![A-Za-z0-9])((?:authorization|(?:set[\s_-]*)?cookie|password|passwd)"# + separator + "(?:" + quoted
            + #"|["'\x60][^\r\n]*|[^"\r\n\[\]{}<>]+)"#
        let token = #"(?i)(?<![A-Za-z0-9_])(?:sk-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9_]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|(?:AKIA|ASIA)[A-Z0-9]{16}|AIza[A-Za-z0-9_-]{30,}|eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{8,})"#
        let syntax: [(pattern: String, replacement: String)] = [
            (#"-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----[\s\S]*?(?:-----END \1-----|\z)"#, "[REDACTED]"),
            (#"(?i)\bdata:[^\s"'\x60<>]{0,160}?,[^\s"'\x60<>]+"#, "[INLINE DATA REMOVED]"),
            (#"(?i)([a-z][a-z0-9+.-]{1,20}://)[^\s:/?@#"'\x60<>]+:[^\s/?@#"'\x60<>]+@"#, "$1[REDACTED]@"),
            (longField, "$1[REDACTED]"),
            (credentialField, "$1[REDACTED]"),
            (#"(?i)\b(Bearer|Basic)[ \t]+[A-Za-z0-9._~+/\-=]{8,}"#, "$1 [REDACTED]"),
            (token, "[REDACTED]"),
        ]
        return try syntax.map { (expression: try NSRegularExpression(pattern: $0.pattern), replacement: $0.replacement) }
    }

    private static func scrub(_ source: String) throws -> (String, Int) {
        let visibleScalars = source.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x09, 0x0A, 0x0D: return true
            case 0x00...0x1F, 0x7F...0x9F, 0x200B, 0x200E...0x200F, 0x202A...0x202E, 0x2060, 0x2066...0x2069, 0xFEFF:
                return false
            default: return true
            }
        }
        var text = String(String.UnicodeScalarView(visibleScalars))
        var count = 0
        for (expression, replacement) in try redactionRules.get() {
            let range = NSRange(text.startIndex..., in: text)
            let matches = expression.numberOfMatches(in: text, range: range)
            if matches != 0 {
                text = expression.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
                count += matches
            }
        }
        return (text, count)
    }

    private struct MessageLayout {
        let role: DSHConversationShareMessage.Role
        let framesetter: CTFramesetter
        let textHeight: CGFloat
        let textLength: Int

        var height: CGFloat { textHeight + 80 }
    }

    fileprivate static func render(_ turns: [DSHConversationShareTurn]) throws -> Data {
        let margin: CGFloat = 36
        let padding: CGFloat = 24
        let gutter: CGFloat = 12
        let turnGap: CGFloat = 14
        let cardWidth = CGFloat(width) - 2 * margin
        let textWidth = cardWidth - 2 * padding
        let ink = CGColor(red: 0.10, green: 0.14, blue: 0.20, alpha: 1)
        let secondary = CGColor(red: 0.22, green: 0.27, blue: 0.34, alpha: 1)
        let body = CTFontCreateWithName("Helvetica Neue" as CFString, 29, nil)
        let title = CTFontCreateWithName("Helvetica Neue Bold" as CFString, 32, nil)
        let legend = CTFontCreateWithName("Helvetica Neue Bold" as CFString, 23, nil)
        var height: CGFloat = margin * 2 + 58
        var layout: [[MessageLayout]] = []
        for turn in turns {
            try Task.checkCancellation()
            let messages = try turn.messages.map { message in
                let framesetter = CTFramesetterCreateWithAttributedString(styled(message.text, font: body, color: ink))
                let size = CTFramesetterSuggestFrameSizeWithConstraints(framesetter, CFRange(location: 0, length: 0),
                                                                       nil, CGSize(width: textWidth, height: .greatestFiniteMagnitude), nil)
                guard size.height.isFinite else { throw DSHConversationShareImageError.cannotRender }
                return MessageLayout(role: message.role, framesetter: framesetter, textHeight: max(38, ceil(size.height) + 6),
                                     textLength: message.text.utf16.count)
            }
            height += messages.reduce(0) { $0 + $1.height + gutter } + turnGap
            guard height <= CGFloat(maximumHeight) else { throw DSHConversationShareImageError.contentTooLarge }
            layout.append(messages)
        }
        let pixels = Int(ceil(height))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue |
                                          CGBitmapInfo.byteOrder32Big.rawValue) else {
            throw DSHConversationShareImageError.cannotRender
        }
        context.setFillColor(CGColor(red: 0.95, green: 0.96, blue: 0.98, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: pixels))
        context.textMatrix = .identity
        var top = CGFloat(pixels) - margin
        drawLine("Conversation", font: title, color: ink, in: context, x: margin, y: top - 32)
        top -= 58
        for turn in layout {
            for row in turn {
                try Task.checkCancellation()
                let bottom = top - row.height
                let card = CGRect(x: margin, y: bottom, width: cardWidth, height: row.height)
                let isUser = row.role == .user
                context.setFillColor(isUser ? CGColor(red: 0.88, green: 0.92, blue: 0.98, alpha: 1)
                                            : CGColor(gray: 1, alpha: 1))
                context.addPath(CGPath(roundedRect: card, cornerWidth: 16, cornerHeight: 16, transform: nil))
                context.fillPath()
                drawLine(isUser ? "User" : "Assistant", font: legend, color: secondary,
                         in: context, x: margin + padding, y: top - 36)
                let rect = CGRect(x: margin + padding, y: bottom + padding, width: textWidth, height: row.textHeight)
                let frame = CTFramesetterCreateFrame(row.framesetter, CFRange(location: 0, length: 0),
                                                     CGPath(rect: rect, transform: nil), nil)
                guard CTFrameGetVisibleStringRange(frame).length == row.textLength else {
                    throw DSHConversationShareImageError.cannotRender
                }
                CTFrameDraw(frame, context)
                top = bottom - gutter
            }
            top -= turnGap
        }
        let output = NSMutableData()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw DSHConversationShareImageError.cannotRender
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw DSHConversationShareImageError.cannotRender }
        guard output.length <= 8 * 1024 * 1024 else { throw DSHConversationShareImageError.contentTooLarge }
        return output as Data
    }

    private static func styled(_ text: String, font: CTFont, color: CGColor) -> CFAttributedString {
        NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ]) as CFAttributedString
    }

    private static func drawLine(_ text: String, font: CTFont, color: CGColor, in context: CGContext, x: CGFloat, y: CGFloat) {
        let line = CTLineCreateWithAttributedString(styled(text, font: font, color: color))
        context.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, context)
    }
}
#endif
