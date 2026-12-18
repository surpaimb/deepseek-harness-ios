import DSHRuntime
import XCTest

#if os(iOS)
import MessageUI
#endif

final class NativeMessageComposerTests: XCTestCase {
    func testMailDraftRetainsPlainBodyAndRejectsHeaderBoundaries() throws {
        let body = "你好\n<a>Plain text</a>"
        let draft = try NativeMailDraft(to: [" recipient@example.invalid "], cc: ["copy@example.invalid"],
                                       subject: "项目笔记", body: body)
        XCTAssertEqual(draft.to, ["recipient@example.invalid"])
        XCTAssertEqual(draft.cc, ["copy@example.invalid"])
        XCTAssertEqual(draft.body, body)
        XCTAssertThrowsError(try NativeMailDraft(to: ["recipient@example.invalid\r\nBcc: other@example.invalid"])) {
            XCTAssertEqual($0 as? NativeMessageComposerError, .invalidMailField)
        }
        XCTAssertThrowsError(try NativeMailDraft(subject: "first\nsecond"))
    }

    func testTextMessageDraftAllowsEditableEmptyRecipientsAndRejectsMultipleNumbersInOneField() throws {
        XCTAssertEqual(try NativeTextMessageDraft(body: "draft").recipients, [])
        XCTAssertEqual(try NativeTextMessageDraft(recipients: [" +1 (202) 555-0100 "]).recipients, ["+1 (202) 555-0100"])
        XCTAssertThrowsError(try NativeTextMessageDraft(recipients: ["5550100,5550101"])) {
            XCTAssertEqual($0 as? NativeMessageComposerError, .invalidPhoneNumber)
        }
    }

    #if os(iOS)
    func testNativeAvailabilityAndEditorSetup() async throws {
        try await MainActor.run {
            let delegate = EditorDelegate()
            let mail = try NativeMailDraft(to: ["recipient@example.invalid"], body: "Fixture")
            if NativeMessageComposer.canComposeMail {
                let editor = try NativeMessageComposer.makeMailEditor(mail, delegate: delegate)
                XCTAssertTrue(editor.mailComposeDelegate === delegate)
            } else {
                XCTAssertThrowsError(try NativeMessageComposer.makeMailEditor(mail, delegate: delegate)) {
                    XCTAssertEqual($0 as? NativeMessageComposerError, .mailUnavailable)
                }
            }
            let text = try NativeTextMessageDraft(recipients: ["+12025550100"], body: "Fixture")
            if NativeMessageComposer.canComposeTextMessage {
                let editor = try NativeMessageComposer.makeTextMessageEditor(text, delegate: delegate)
                XCTAssertEqual(editor.recipients, text.recipients)
                XCTAssertEqual(editor.body, text.body)
            } else {
                XCTAssertThrowsError(try NativeMessageComposer.makeTextMessageEditor(text, delegate: delegate)) {
                    XCTAssertEqual($0 as? NativeMessageComposerError, .textMessageUnavailable)
                }
            }
        }
    }

    @MainActor
    private final class EditorDelegate: NSObject, MFMailComposeViewControllerDelegate, MFMessageComposeViewControllerDelegate {
        nonisolated func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {}
        nonisolated func messageComposeViewController(_ controller: MFMessageComposeViewController, didFinishWith result: MessageComposeResult) {}
    }
    #endif
}
