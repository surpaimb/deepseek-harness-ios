import Foundation

#if os(iOS)
import ImageIO
import Photos
import UniformTypeIdentifiers
#endif

extension NativeCapabilities {
    /// Adds the still image bytes approved by the user, returning a local Photos receipt when available.
    public func addPhotoToLibrary(_ confirmedImage: Data) async throws -> String? {
        let status = status(for: .photosAdd)
        guard status == .available else { throw NativeCapabilityError.unavailable(.photosAdd, status) }
        #if os(iOS)
        guard confirmedImage.count <= 16 * 1024 * 1024 else { throw DSHWorkspaceError.fileTooLarge }
        guard let source = CGImageSourceCreateWithData(confirmedImage as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) == 1,
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), [.jpeg, .png, .heic].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...16384).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...16384).contains(height),
              width * height <= 50_000_000 else { throw NativeCapabilityError.invalidImage }
        try Task.checkCancellation()

        let receipt = PhotoAdditionReceipt()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.uniformTypeIdentifier = identifier
            request.addResource(with: .photo, data: confirmedImage, options: options)
            receipt.capture(request.placeholderForCreatedAsset?.localIdentifier)
        }
        return receipt.value
        #else
        throw NativeCapabilityError.unavailable(.photosAdd, .unsupported)
        #endif
    }

    #if os(iOS)
    func photoAdditionStatus() -> NativeCapabilityStatus {
        Self.photoAdditionStatus(PHPhotoLibrary.authorizationStatus(for: .addOnly))
    }

    func requestPhotoAdditionAuthorization() async -> NativeCapabilityStatus {
        Self.photoAdditionStatus(await PHPhotoLibrary.requestAuthorization(for: .addOnly))
    }

    private static func photoAdditionStatus(_ status: PHAuthorizationStatus) -> NativeCapabilityStatus {
        switch status {
        case .authorized: return .available
        case .notDetermined: return .requiresAuthorization
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .unsupported
        }
    }
    #endif
}

#if os(iOS)
private final class PhotoAdditionReceipt: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: String?

    func capture(_ identifier: String?) {
        lock.lock()
        defer { lock.unlock() }
        self.identifier = identifier
    }

    var value: String? {
        lock.lock()
        defer { lock.unlock() }
        return identifier
    }
}
#endif
