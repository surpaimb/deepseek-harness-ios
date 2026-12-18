import DSHRuntime
import DSHWatchSupport
import Foundation
import UIKit
import UniformTypeIdentifiers

@MainActor
enum SelectedCapabilitiesSmoke {
    enum Phase: String { case selections, locationGranted, locationRevoked, watchUnavailable }

    struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        var error: String? = nil
        var watchStatus: String? = nil
    }

    static func verify(_ phase: Phase, runID: UUID) async -> Report {
        let capabilities = NativeCapabilities()
        do {
            let checks: [String: Bool]
            switch phase {
            case .selections:
                checks = try await verifySelections(capabilities, runID: runID)
            case .locationGranted:
                let fix = try await capabilities.currentLocation()
                checks = ["authorized": capabilities.status(for: .location) == .available,
                          "fixture": abs(fix.latitude - 51.4779) < 0.01 && abs(fix.longitude) < 0.01]
            case .locationRevoked:
                checks = ["denied": capabilities.status(for: .location) == .denied,
                          "blocked": await locationReadBlocked(capabilities)]
            case .watchUnavailable:
                return try await verifyWatchUnavailable()
            }
            return Report(passed: checks.values.allSatisfy { $0 }, checks: checks)
        } catch {
            let detail = error as NSError
            return Report(passed: false, checks: [:], error: "\(detail.domain) (\(detail.code))")
        }
    }

    private static func verifyWatchUnavailable() async throws -> Report {
        var decisionReceived = false
        let relay = try DSHWatchPhoneRelay { _, _ in decisionReceived = true }
        relay.activate()
        for _ in 0..<30 where relay.availability == .inactive { try await Task.sleep(nanoseconds: 100_000_000) }
        let availability = relay.availability
        let session = UUID()
        let publicationBlocked: Bool
        do {
            try relay.publish(.init(sessionID: session, phase: .running))
            publicationBlocked = false
        } catch {
            publicationBlocked = error as? DSHWatchRelayError == .unavailable(availability)
        }
        let offerBlocked: Bool
        do {
            try relay.offerApproval(for: session)
            offerBlocked = false
        } catch {
            offerBlocked = error as? DSHWatchRelayError == .unavailable(availability)
        }
        let checks = ["noPairedDevice": availability == .unsupported || availability == .unpaired,
                      "publicationBlocked": publicationBlocked, "approvalBlocked": offerBlocked, "noDecision": !decisionReceived]
        return Report(passed: checks.values.allSatisfy { $0 }, checks: checks, watchStatus: String(describing: availability))
    }

    private static func verifySelections(_ capabilities: NativeCapabilities, runID: UUID) async throws -> [String: Bool] {
        let fixture = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
            context.cgContext.setFillColor(UIColor.blue.cgColor)
            context.cgContext.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(runID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("fixture.png")
        try fixture.write(to: file)

        let workspace = try DSHWorkspace(id: "native-smoke-\(runID.uuidString)")
        let imported = try await workspace.importFile(from: file)
        let importedBytes = try await workspace.read(imported)

        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.png.identifier, fileOptions: [], visibility: .ownProcess) { completion in
            completion(file, false, nil)
            return nil
        }
        let photo = try await capabilities.readSelectedPhoto(from: provider)
        let missingSpeechUsage = NativeCapabilityStatus.missingUsageDescription("NSSpeechRecognitionUsageDescription")
        let speechStatus = try await capabilities.requestAuthorization(for: .speechTranscription)
        let healthMissing = NativeCapabilityStatus.missingUsageDescription("NSHealthShareUsageDescription")
        let healthStatus = try await capabilities.requestAuthorization(for: .healthSteps)
        var alarmExpected = NativeCapabilityStatus.unsupported
        #if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        if #available(iOS 26.0, *) { alarmExpected = .missingUsageDescription("NSAlarmKitUsageDescription") }
        #endif
        let alarmStatus = try await capabilities.requestAuthorization(for: .alarms)
        let end = Date()
        let healthReadBlocked = await rejects(.unavailable(.healthSteps, healthMissing)) {
            _ = try await capabilities.healthStepCount(from: end.addingTimeInterval(-3600), to: end)
        }
        let healthRangeBlocked = await rejects(.invalidDateRange) {
            _ = try await capabilities.healthStepCount(from: end.addingTimeInterval(-32 * 24 * 60 * 60), to: end)
        }
        let alarmWriteBlocked = await rejects(.unavailable(.alarms, alarmExpected)) {
            try await capabilities.scheduleAlarm(id: runID, at: end.addingTimeInterval(3600), title: "Simulator fixture")
        }
        return [
            "files": capabilities.status(for: .files) == .available && importedBytes == fixture,
            "photos": capabilities.status(for: .photos) == .available && photo.contentType == .png && photo.data == fixture,
            "photoSizeLimit": await photoExceedsLimit(capabilities, provider: provider),
            "speechPermission": speechStatus == missingSpeechUsage,
            "healthPermission": healthStatus == healthMissing && healthReadBlocked,
            "healthRange": healthRangeBlocked,
            "alarmPermission": alarmStatus == alarmExpected && alarmWriteBlocked,
        ]
    }

    private static func rejects(_ expected: NativeCapabilityError, operation: () async throws -> Void) async -> Bool {
        do {
            try await operation()
            return false
        } catch {
            return error as? NativeCapabilityError == expected
        }
    }

    private static func photoExceedsLimit(_ capabilities: NativeCapabilities, provider: NSItemProvider) async -> Bool {
        do {
            _ = try await capabilities.readSelectedPhoto(from: provider, maxBytes: 1)
            return false
        } catch {
            return error as? DSHWorkspaceError == .fileTooLarge
        }
    }

    private static func locationReadBlocked(_ capabilities: NativeCapabilities) async -> Bool {
        do {
            _ = try await capabilities.currentLocation()
            return false
        } catch {
            return error as? NativeCapabilityError == .unavailable(.location, .denied)
        }
    }
}
