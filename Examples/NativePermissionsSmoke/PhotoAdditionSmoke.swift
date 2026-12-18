import DSHRuntime
import Foundation
import Photos
import UIKit

@MainActor
enum PhotoAdditionSmoke {
    enum Phase: String {
        case photoAddReset, photoAddGranted, photoAddRevoked
    }

    struct Report: Encodable {
        let passed: Bool
        let checks: [String: Bool]
        let addStatus: String
        let error: String?
    }

    static func verify(_ phase: Phase, runID: UUID) async -> Report {
        let capability = NativeCapabilities()
        let status = capability.status(for: .photosAdd)
        let directory = URL.documentsDirectory.appendingPathComponent(runID.uuidString, isDirectory: true)
        var checks = [String: Bool]()
        var failure: String?
        do {
            switch phase {
            case .photoAddReset, .photoAddRevoked:
                let expected: NativeCapabilityStatus = phase == .photoAddReset ? .requiresAuthorization : .denied
                checks["expectedAuthorization"] = status == expected
                do {
                    _ = try await capability.addPhotoToLibrary(image())
                    checks["saveBlocked"] = false
                } catch NativeCapabilityError.unavailable(.photosAdd, let blocked) {
                    checks["saveBlocked"] = blocked == expected
                }
            case .photoAddGranted:
                checks["addOnlyAuthorized"] = status == .available
                checks["readWriteNotGranted"] = PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized
                do {
                    _ = try await capability.addPhotoToLibrary(Data("not an image".utf8))
                    checks["invalidImageRejected"] = false
                } catch NativeCapabilityError.invalidImage {
                    checks["invalidImageRejected"] = true
                }
                do {
                    _ = try await capability.addPhotoToLibrary(Data(count: 16 * 1024 * 1024 + 1))
                    checks["oversizedImageRejected"] = false
                } catch DSHWorkspaceError.fileTooLarge {
                    checks["oversizedImageRejected"] = true
                }
                let bytes = image()
                let identifier = try await capability.addPhotoToLibrary(bytes)
                checks["photoAdditionCompleted"] = true
                checks["receivedAssetIdentifier"] = identifier?.isEmpty == false
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try bytes.write(to: directory.appendingPathComponent("synthetic-photo.png"), options: .atomic)
            }
        } catch {
            failure = String(describing: error)
        }
        return Report(passed: failure == nil && !checks.isEmpty && checks.values.allSatisfy { $0 },
                      checks: checks, addStatus: String(describing: status), error: failure)
    }

    private static func image() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 24, height: 16), format: format).pngData { renderer in
            UIColor.systemMint.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 24, height: 16))
        }
    }
}
