import Darwin
import Foundation
import XCTest
@testable import DSHRuntime

final class DSHWorkspaceImportTests: XCTestCase {
    func testBoundedImportDoesNotPublishPartialFile() async throws {
        let workspace = try DSHWorkspace(id: ".bounded-import-\(UUID().uuidString)")
        let source = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let data = Data(repeating: 0x5A, count: 70 * 1024)
        try data.write(to: source)
        defer {
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: workspace.rootURL)
        }
        do {
            try await workspace.importFile(from: source, to: "selected", maxBytes: data.count - 1)
            XCTFail("A file larger than its limit was published")
        } catch DSHWorkspaceError.fileTooLarge {}
        let afterFailedImport = try await workspace.list()
        XCTAssertTrue(afterFailedImport.isEmpty)

        let path = try await workspace.importFile(from: source, to: "selected", maxBytes: data.count)
        let copy = try await workspace.read(path)
        XCTAssertEqual(copy, data)
        let selected = try await workspace.readSelectedFile(source, maxBytes: data.count)
        XCTAssertEqual(selected, data)
    }

    func testSelectedExportPreservesExistingDestination() async throws {
        let workspace = try DSHWorkspace(id: ".selected-export-\(UUID().uuidString)")
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: workspace.rootURL)
        }
        let payload = Data("selected document".utf8)
        try await workspace.write(payload, to: "report.txt")
        let entries = try await workspace.list()
        let selected = try XCTUnwrap(entries.first)
        let output = try await workspace.exportFile("report.txt", matching: selected, to: folder)
        XCTAssertEqual(try Data(contentsOf: output), payload)

        let existing = Data("destination's version".utf8)
        try existing.write(to: output, options: .atomic)
        do {
            _ = try await workspace.exportFile("report.txt", matching: selected, to: folder)
            XCTFail("Selected export overwrote a file")
        } catch let error as DSHWorkspaceError {
            XCTAssertEqual(error, .fileSystem(EEXIST))
        }
        XCTAssertEqual(try Data(contentsOf: output), existing)
    }

    func testSelectedExportRejectsReplacedSource() async throws {
        let workspace = try DSHWorkspace(id: ".stale-export-\(UUID().uuidString)")
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: workspace.rootURL)
        }
        try await workspace.write(Data("old".utf8), to: "selected.txt")
        let entries = try await workspace.list()
        let selected = try XCTUnwrap(entries.first)
        try await workspace.write(Data("new".utf8), to: "selected.txt", replaceExisting: true)

        do {
            _ = try await workspace.exportFile("selected.txt", matching: selected, to: folder)
            XCTFail("A replacement file was exported")
        } catch let error as DSHWorkspaceError {
            XCTAssertEqual(error, .fileSystem(ESTALE))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}
