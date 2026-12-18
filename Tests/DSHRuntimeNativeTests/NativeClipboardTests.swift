import XCTest
@testable import DSHRuntime

#if os(iOS)
import UIKit
#endif

final class NativeClipboardTests: XCTestCase {
    func testTextRetainsWhitespaceAndBoundsUTF8() throws {
        let text = "\n 本机笔记 \t"
        XCTAssertEqual(try NativeClipboardText(text).value, text)
        XCTAssertNoThrow(try NativeClipboardText(String(repeating: "é", count: 32_768)))
        XCTAssertThrowsError(try NativeClipboardText(String(repeating: "é", count: 32_769))) {
            XCTAssertEqual($0 as? NativeClipboardError, .textTooLarge)
        }
        XCTAssertThrowsError(try NativeClipboardText("")) {
            XCTAssertEqual($0 as? NativeClipboardError, .noText)
        }
    }

    #if os(iOS)
    func testCopyWritesSelectedUnicodeTextToAnIsolatedPasteboard() async throws {
        try await MainActor.run {
            let name = UIPasteboard.Name("dev.dshruntime.clipboard-test.\(UUID().uuidString)")
            let pasteboard = try XCTUnwrap(UIPasteboard(name: name, create: true))
            defer { UIPasteboard.remove(withName: name) }
            let text = try NativeClipboardText("仅复制选中的文字 🌱")
            NativeClipboard.copy(text, to: pasteboard)
            XCTAssertEqual(pasteboard.strings, [text.value])
        }
    }
    #endif
}
