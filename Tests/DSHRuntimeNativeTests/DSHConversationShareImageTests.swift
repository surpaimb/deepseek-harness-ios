#if os(iOS) || os(macOS)
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import DSHRuntime

final class DSHConversationShareImageTests: XCTestCase {
    func testMasksCommonCredentialPatternsAndInlineDataBeforePreview() throws {
        let raw = """
        日志保留 public text
        Authorization: Bearer opaque-verification-value
        Cookie: sid=sandbox-session-fixture; signature=signed-cookie-fixture
        **API key:** \u{60}_another-custom-value\u{60}
        password=correct horse battery staple
        "access_token": "token with spaces"
        "access_key_id": "synthetic-cloud-identifier"
        "access_key_secret": "synthetic-cloud-value"
        url=https://person:copied-db-password@example.com/path?token=private-query-value&public=1
        common key ghp_1234567890abcdefghijABCDEFGHIJ
        data:image/png;base64,YWJjZGVmZ2g=
        -----BEGIN PRIVATE KEY-----
        unprintable-private-data
        -----END PRIVATE KEY-----
        API\u{200B}_KEY=hidden-behind-zero-width
        Final line
        """
        let preview = try DSHConversationShareImage.prepare(turns: [turn("safe", .user, raw)], selectedTurnIDs: ["safe"])
        let text = try XCTUnwrap(preview.turns.first?.messages.first?.text)
        XCTAssertEqual(text, try DSHConversationShareImage.redactedDisplayText(raw))
        for secret in ["opaque-verification-value", "sandbox-session-fixture", "signed-cookie-fixture",
                       "synthetic-cloud-identifier", "synthetic-cloud-value", "_another-custom-value", "correct horse battery staple",
                       "token with spaces", "copied-db-password", "private-query-value",
                       "ghp_1234567890abcdefghijABCDEFGHIJ", "YWJjZGVmZ2g=", "unprintable-private-data",
                       "hidden-behind-zero-width"] {
            XCTAssertFalse(text.contains(secret), "A fixture credential remained in the preview")
        }
        XCTAssertEqual(preview.redactionCount, 13)
        XCTAssertTrue(text.contains("日志保留 public text"))
        XCTAssertTrue(text.contains("example.com/path?token=[REDACTED]&public=1"))
        XCTAssertTrue(text.contains("[INLINE DATA REMOVED]"))
        XCTAssertTrue(text.contains("Final line"))
    }

    func testOnlySelectedSanitizedPixelsReachThePNGInDisplayOrder() throws {
        let one = turn("1", .user, "API key=opaque-example-one")
        let omitted = turn("2", .assistant, String(repeating: "Picture intentionally left out.", count: 45_000))
        let three = turn("3", .assistant, "第三轮：共享的一段消息")
        let preview = try DSHConversationShareImage.prepare(turns: [one, omitted, three], selectedTurnIDs: ["3", "1"])
        XCTAssertEqual(preview.turns.map(\.id), ["1", "3"])
        XCTAssertEqual(preview.turns.map { $0.messages[0].text }, ["API key=[REDACTED]", "第三轮：共享的一段消息"])
        let output = try preview.png()
        let expected = try DSHConversationShareImage.prepare(
            turns: [turn("X", .user, "API key=[REDACTED]"), three], selectedTurnIDs: ["X", "3"]
        )
        let actualImage = try decodePNG(output)
        let expectedImage = try decodePNG(expected.png())
        XCTAssertEqual(actualImage.width, 900)
        XCTAssertGreaterThan(actualImage.height, 350)
        XCTAssertEqual(actualImage.height, expectedImage.height)
        let actualPixels = try XCTUnwrap(actualImage.dataProvider?.data) as Data
        let expectedPixels = try XCTUnwrap(expectedImage.dataProvider?.data) as Data
        XCTAssertEqual(actualPixels, expectedPixels)
        XCTAssertGreaterThan(Set(actualPixels).count, 20, "The rendered image should contain text at multiple alpha-adjusted edge values")
    }

    func testLongPNGFitsShareBudgetAndExcessHeightFailsBeforeAllocation() throws {
        let long = turn("1", .assistant, String(repeating: "Line for the exported transcript\n", count: 175))
        let result = try DSHConversationShareImage.prepare(turns: [long], selectedTurnIDs: ["1"])
        let image = try decodePNG(result.png())
        XCTAssertGreaterThan(image.height, 4096)
        XCTAssertLessThanOrEqual(image.height, 10_000)

        let tooTall = turn("2", .assistant, String(repeating: "Line\n", count: 800))
        let rejected = try DSHConversationShareImage.prepare(turns: [tooTall], selectedTurnIDs: ["2"])
        XCTAssertThrowsError(try rejected.png()) { error in
            XCTAssertEqual(error as? DSHConversationShareImageError, .contentTooLarge)
        }
    }

    func testRejectsEmptyUnknownDuplicateAndOversizedSelectedInput() throws {
        let item = turn("1", .user, "A normal message")
        for ids: Set<String> in [[], ["1", "unknown"]] {
            XCTAssertThrowsError(try DSHConversationShareImage.prepare(turns: [item], selectedTurnIDs: ids))
        }
        XCTAssertThrowsError(try DSHConversationShareImage.prepare(turns: [item, item], selectedTurnIDs: ["1"]))
        let excessive = turn("selected", .user, String(repeating: "x", count: 25 * 1024))
        XCTAssertThrowsError(try DSHConversationShareImage.prepare(turns: [excessive], selectedTurnIDs: ["selected"])) { error in
            XCTAssertEqual(error as? DSHConversationShareImageError, .contentTooLarge)
        }
    }

    private func turn(_ id: String, _ role: DSHConversationShareMessage.Role, _ text: String) -> DSHConversationShareTurn {
        .init(id: id, messages: [.init(role: role, text: text)])
    }

    private func decodePNG(_ data: Data) throws -> CGImage {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        XCTAssertEqual(CGImageSourceGetCount(source), 1)
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }
}
#endif
