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
            let importFolder = documents.appendingPathComponent("DSH Inbox", isDirectory: true)
            let exportFolder = documents.appendingPathComponent("DSH Outbox", isDirectory: true)
            for folder in [importFolder, exportFolder] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data("synthetic first".utf8).write(to: importFolder.appendingPathComponent("incoming-dsh-1.txt"))
            try Data("synthetic second".utf8).write(to: importFolder.appendingPathComponent("incoming-dsh-2.txt"))
            let previous = exportFolder.appendingPathComponent("outgoing-dsh.txt")
            if FileManager.default.fileExists(atPath: previous.path) { try FileManager.default.removeItem(at: previous) }
            result = "Synthetic files ready"
        } catch {
            result = "Fixture failure: \(error.localizedDescription)"
        }
    }
}
