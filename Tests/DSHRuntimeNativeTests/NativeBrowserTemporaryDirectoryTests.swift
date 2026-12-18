import Foundation
import XCTest
@testable import DSHRuntime

final class NativeBrowserTemporaryDirectoryTests: XCTestCase {
    func testOpeningBrowserReapsAbandonedStorageAndPreservesLiveStorage() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: root) }

        let abandoned = root.appendingPathComponent("DSHBrowser-" + UUID().uuidString, isDirectory: true)
        let oldUpload = abandoned.appendingPathComponent("upload-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: oldUpload, withIntermediateDirectories: true)
        let payload = Data("Fixture upload".utf8)
        try payload.write(to: oldUpload.appendingPathComponent("fixture.txt"))
        let unrelated = root.appendingPathComponent("DSHBrowser-unrelated", isDirectory: true)
        try manager.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("DSHBrowser-" + UUID().uuidString)
        try manager.createSymbolicLink(at: link, withDestinationURL: unrelated)
        let regularFile = root.appendingPathComponent("DSHBrowser-" + UUID().uuidString)
        try payload.write(to: regularFile)

        let first = try NativeBrowserTemporaryDirectory(in: root)
        XCTAssertFalse(manager.fileExists(atPath: abandoned.path))
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))
        XCTAssertNoThrow(try manager.destinationOfSymbolicLink(atPath: link.path))
        XCTAssertEqual(try Data(contentsOf: regularFile), payload)

        let liveUpload = first.url.appendingPathComponent("fixture.txt")
        try payload.write(to: liveUpload)
        let secondURL = try withExtendedLifetime(first) {
            let second = try NativeBrowserTemporaryDirectory(in: root)
            XCTAssertEqual(try Data(contentsOf: liveUpload), payload)
            XCTAssertTrue(manager.fileExists(atPath: second.url.path))
            return second.url
        }
        XCTAssertFalse(manager.fileExists(atPath: secondURL.path))
    }
}
