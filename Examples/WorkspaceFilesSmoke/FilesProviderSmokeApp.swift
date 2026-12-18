import SwiftUI

@main
struct FilesProviderSmokeApp: App {
    @State private var result = "Preparing fixtures"

    var body: some Scene {
        WindowGroup { Text(result).task { seed() } }
    }

    private func seed() {
        do {
            let documents = URL.documentsDirectory
            let arguments = CommandLine.arguments
            let key = arguments.firstIndex(of: "--picker-fixture-key")
                .flatMap { arguments.dropFirst($0 + 1).first }
            let inbox = key.map { $0 + "-inbox" } ?? "DSH Inbox"
            let outbox = key.map { $0 + "-outbox" } ?? "DSH Outbox"
            let filePrefix = key.map { $0 + "-in" } ?? "incoming-dsh"
            let importFolder = documents.appendingPathComponent(inbox, isDirectory: true)
            let exportFolder = documents.appendingPathComponent(outbox, isDirectory: true)
            for folder in [importFolder, exportFolder] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data("synthetic first".utf8).write(to: importFolder.appendingPathComponent(filePrefix + "-1.txt"))
            try Data("synthetic second".utf8).write(to: importFolder.appendingPathComponent(filePrefix + "-2.txt"))
            result = "Synthetic files ready"
        } catch {
            result = "Fixture failure: \(error.localizedDescription)"
        }
    }
}
