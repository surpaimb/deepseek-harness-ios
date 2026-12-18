import Foundation

#if os(iOS)
import ImageIO
import UniformTypeIdentifiers

/// An image representation returned by a host-presented system photo picker.
public struct NativeSelectedPhoto: Sendable, Equatable {
    public let data: Data
    public let contentType: UTType
}

extension NativeCapabilities {
    /// Pass the item provider from a user-selected `PHPickerResult`.
    public func readSelectedPhoto(
        from item: NSItemProvider, maxBytes: Int = 8 * 1024 * 1024
    ) async throws -> NativeSelectedPhoto {
        guard (1...32 * 1024 * 1024).contains(maxBytes) else { throw DSHWorkspaceError.fileTooLarge }
        guard let type = item.registeredTypeIdentifiers.compactMap({ UTType($0) })
            .first(where: { $0.conforms(to: .image) }) else {
            throw NativeCapabilityError.invalidPhotoSelection
        }
        try Task.checkCancellation()

        let result = AsyncThrowingStream<NativeSelectedPhoto, Error> { continuation in
            let progress = item.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                if let error { continuation.finish(throwing: error); return }
                do {
                    guard let url else { throw NativeCapabilityError.invalidPhotoSelection }
                    // The provider's temporary URL expires when this callback returns.
                    continuation.yield(try Self.readPhoto(at: url, maxBytes: maxBytes))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable reason in
                if case .cancelled = reason { progress.cancel() }
            }
        }
        return try await receiveNativeValue(from: result, capability: .photos, timeoutSeconds: 30)
    }

    private nonisolated static func readPhoto(at url: URL, maxBytes: Int) throws -> NativeSelectedPhoto {
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false else {
            throw NativeCapabilityError.invalidPhotoSelection
        }
        if let size = attributes.fileSize, size > maxBytes { throw DSHWorkspaceError.fileTooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let bytes = try file.read(upToCount: min(64 * 1024, maxBytes - data.count + 1)), !bytes.isEmpty {
            guard bytes.count <= maxBytes - data.count else { throw DSHWorkspaceError.fileTooLarge }
            data.append(bytes)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String), type.conforms(to: .image) else {
            throw NativeCapabilityError.invalidPhotoSelection
        }
        return NativeSelectedPhoto(data: data, contentType: type)
    }
}
#endif
