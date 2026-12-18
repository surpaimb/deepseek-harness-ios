import DSHRuntime
import Foundation
import SwiftUI

@main
@MainActor
struct PermissionSmokeApp: App {
    @State private var summary = "Checking native capabilities"

    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.arguments.contains("--dsh-browser-selection") {
                BrowserSelectionSmoke()
            } else if let port = BrowserSessionSmoke.port(arguments: ProcessInfo.processInfo.arguments) {
                BrowserSessionSmoke(port: port)
            } else if let port = BrowserUploadSmoke.port(arguments: ProcessInfo.processInfo.arguments) {
                BrowserUploadSmoke(port: port)
            } else {
                Text(summary)
                    .padding()
                    .task {
                        do {
                            summary = try await runSmoke()
                        } catch {
                            summary = error.localizedDescription
                        }
                    }
            }
        }
    }

    private enum Phase: String {
        case reset, granted, revoked

        var expectedStatus: NativeCapabilityStatus {
            switch self {
            case .reset: return .requiresAuthorization
            case .granted: return .available
            case .revoked: return .denied
            }
        }
    }

    private struct Report: Encodable {
        let phase: String
        let passed: Bool
        let expectedStatus: String
        let observedStatus: String
        let read: String
    }

    private func runSmoke() async throws -> String {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.count == 3, let runID = UUID(uuidString: arguments[2]) else {
            return "Run scripts/smoke-native-permissions-ios.sh to test native capabilities."
        }
        let phase = arguments[1]
        if let contacts = Phase(rawValue: phase) {
            return try write(verifyContacts(contacts, runID: runID), for: phase, runID: runID)
        }
        if let actions = NativeActionsSmoke.Phase(rawValue: phase) {
            return try write(await NativeActionsSmoke.verify(actions, runID: runID), for: phase, runID: runID)
        }
        if let photo = PhotoAdditionSmoke.Phase(rawValue: phase) {
            return try write(await PhotoAdditionSmoke.verify(photo, runID: runID), for: phase, runID: runID)
        }
        if let albums = PhotoAlbumSmoke.Phase(rawValue: phase) {
            return try write(await PhotoAlbumSmoke.verify(albums, runID: runID), for: phase, runID: runID)
        }
        guard let selected = SelectedCapabilitiesSmoke.Phase(rawValue: phase) else { return "Unknown test phase" }
        return try write(await SelectedCapabilitiesSmoke.verify(selected, runID: runID), for: phase, runID: runID)
    }

    private func verifyContacts(_ phase: Phase, runID: UUID) -> Report {
        let contacts = NativeCapabilities()
        let status = contacts.status(for: .contacts)
        let read: String
        do {
            let matches = try contacts.contacts(matching: "DSHPermissionSmoke\(runID.uuidString)")
            read = matches.isEmpty ? "empty" : "unexpectedMatch"
        } catch NativeCapabilityError.unavailable(.contacts, let observed) {
            read = observed == phase.expectedStatus ? "blocked" : "unexpectedStatus"
        } catch {
            read = "unexpectedError"
        }

        return Report(
            phase: phase.rawValue,
            passed: status == phase.expectedStatus && read == (phase == .granted ? "empty" : "blocked"),
            expectedStatus: String(describing: phase.expectedStatus),
            observedStatus: String(describing: status),
            read: read
        )
    }

    private func write(_ report: some Encodable, for phase: String, runID: UUID) throws -> String {
        let directory = URL.documentsDirectory.appendingPathComponent(runID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: directory.appendingPathComponent("\(phase).json"), options: .atomic)
        return "Native capability report written"
    }
}
