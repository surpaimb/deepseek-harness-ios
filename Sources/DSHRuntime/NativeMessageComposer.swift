import Foundation

public enum NativeMessageComposerError: Error, Equatable, LocalizedError, Sendable {
    case invalidMailField
    case invalidPhoneNumber
    case mailUnavailable
    case textMessageUnavailable

    public var errorDescription: String? {
        switch self {
        case .invalidMailField: return "Use a single line for the subject and one address per recipient."
        case .invalidPhoneNumber: return "Enter one phone number per recipient."
        case .mailUnavailable: return "Mail composition is unavailable on this device."
        case .textMessageUnavailable: return "Text message composition is unavailable on this device."
        }
    }
}

public struct NativeMailDraft: Equatable, Sendable {
    public let to: [String]
    public let cc: [String]
    public let bcc: [String]
    public let subject: String
    public let body: String

    public init(to: [String] = [], cc: [String] = [], bcc: [String] = [], subject: String = "", body: String = "") throws {
        guard subject.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw NativeMessageComposerError.invalidMailField
        }
        self.to = try Self.addresses(to)
        self.cc = try Self.addresses(cc)
        self.bcc = try Self.addresses(bcc)
        self.subject = subject
        self.body = body
    }

    private static func addresses(_ values: [String]) throws -> [String] {
        let separators = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: ",;"))
        return try values.map { value in
            let address = value.trimmingCharacters(in: .whitespaces)
            guard !address.isEmpty, address.rangeOfCharacter(from: separators) == nil else {
                throw NativeMessageComposerError.invalidMailField
            }
            return address
        }
    }
}

public struct NativeTextMessageDraft: Equatable, Sendable {
    public let recipients: [String]
    public let body: String

    public init(recipients: [String] = [], body: String = "") throws {
        let digits = CharacterSet(charactersIn: "0123456789")
        let formatting = CharacterSet(charactersIn: "+-() ")
        self.recipients = try recipients.map { value in
            let number = value.trimmingCharacters(in: .whitespaces)
            guard number.rangeOfCharacter(from: digits) != nil,
                  number.rangeOfCharacter(from: digits.union(formatting).inverted) == nil else {
                throw NativeMessageComposerError.invalidPhoneNumber
            }
            return number
        }
        self.body = body
    }
}

#if os(iOS)
import MessageUI

@MainActor
public enum NativeMessageComposer {
    public static var canComposeMail: Bool { MFMailComposeViewController.canSendMail() }
    public static var canComposeTextMessage: Bool { MFMessageComposeViewController.canSendText() }

    /// The host presents and dismisses the system editor in response to user interaction.
    public static func makeMailEditor(_ draft: NativeMailDraft, delegate: MFMailComposeViewControllerDelegate) throws -> MFMailComposeViewController {
        guard canComposeMail else { throw NativeMessageComposerError.mailUnavailable }
        let editor = MFMailComposeViewController()
        editor.mailComposeDelegate = delegate
        editor.setToRecipients(draft.to)
        editor.setCcRecipients(draft.cc)
        editor.setBccRecipients(draft.bcc)
        editor.setSubject(draft.subject)
        editor.setMessageBody(draft.body, isHTML: false)
        return editor
    }

    /// The system editor lets the user review, change, send, or cancel the draft.
    public static func makeTextMessageEditor(_ draft: NativeTextMessageDraft, delegate: MFMessageComposeViewControllerDelegate) throws -> MFMessageComposeViewController {
        guard canComposeTextMessage else { throw NativeMessageComposerError.textMessageUnavailable }
        let editor = MFMessageComposeViewController()
        editor.messageComposeDelegate = delegate
        editor.recipients = draft.recipients
        editor.body = draft.body
        return editor
    }
}
#endif
