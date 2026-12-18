import Foundation
import UniformTypeIdentifiers

/// Copies user-selected item provider representations while their temporary URLs are still valid.
@MainActor
public enum DSHShareCapture {
    public static func capture(from providers: [NSItemProvider]) async throws -> [DSHShareAttachment] {
        guard (1...DSHShareInbox.maximumAttachments).contains(providers.count) else { throw DSHShareInboxError.tooManyAttachments }
        var attachments: [DSHShareAttachment] = []
        var remaining = DSHShareInbox.maximumEntryBytes
        for provider in providers {
            let attachment = try await captureOne(provider, maxBytes: min(remaining, DSHShareInbox.maximumAttachmentBytes))
            try attachment.validate()
            let size = attachment.summary.byteCount
            guard size <= remaining else { throw DSHShareInboxError.entryTooLarge }
            remaining -= size
            attachments.append(attachment)
        }
        return attachments
    }

    private static func captureOne(_ provider: NSItemProvider, maxBytes: Int) async throws -> DSHShareAttachment {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }
        let preferredName = provider.suggestedName
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier), provider.canLoadObject(ofClass: NSURL.self) {
            return try await receive { completion in
                provider.loadObject(ofClass: NSURL.self) { object, error in
                    completion.finish(result: Result {
                        if let error { throw error }
                        guard let object = object as? NSURL else { throw DSHShareInboxError.invalidAttachment }
                        let url = object as URL
                        if url.isFileURL { return try captureSelectedFile(url, preferredName: preferredName, maxBytes: maxBytes) }
                        return DSHShareAttachment(.link(url))
                    })
                }
            }
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier), provider.canLoadObject(ofClass: NSString.self) {
            return try await receive { completion in
                provider.loadObject(ofClass: NSString.self) { object, error in
                    completion.finish(result: Result {
                        if let error { throw error }
                        guard let object = object as? NSString else { throw DSHShareInboxError.invalidAttachment }
                        return DSHShareAttachment(.text(object as String))
                    })
                }
            }
        }
        guard let type = types.first(where: { $0.conforms(to: .data) && !$0.conforms(to: .url) }) else {
            throw DSHShareInboxError.unsupportedAttachment
        }
        return try await receive { completion in
            provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                completion.finish(result: Result {
                    if let error { throw error }
                    guard let url else { throw DSHShareInboxError.invalidAttachment }
                    return try captureFile(url, preferredName: preferredName, type: type, maxBytes: maxBytes)
                })
            }
        }
    }

    private nonisolated static func captureSelectedFile(_ url: URL, preferredName: String?, maxBytes: Int) throws -> DSHShareAttachment {
        guard url.isFileURL else { throw DSHShareInboxError.invalidAttachment }
        let coordinated = url.startAccessingSecurityScopedResource()
        defer { if coordinated { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<DSHShareAttachment, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { selected in
            result = Result {
                let type = UTType(filenameExtension: selected.pathExtension) ?? .data
                return try captureFile(selected, preferredName: preferredName, type: type, maxBytes: maxBytes)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw DSHShareInboxError.invalidAttachment }
        return try result.get()
    }

    private nonisolated static func captureFile(_ url: URL, preferredName: String?, type: UTType, maxBytes: Int) throws -> DSHShareAttachment {
        let data = try DSHShareInbox.readRegularFile(at: url, maxBytes: maxBytes)
        let suggested = preferredName?.replacingOccurrences(of: "\\", with: "/") ?? url.lastPathComponent
        let component = (suggested as NSString).lastPathComponent
        let base = (1...200).contains(component.utf8.count) && component != "." && component != ".." && !component.contains("/")
            && component.rangeOfCharacter(from: .controlCharacters) == nil ? component : "Attachment"
        let suffix = url.pathExtension.isEmpty ? type.preferredFilenameExtension : url.pathExtension
        let name = (base as NSString).pathExtension.isEmpty && suffix != nil ? "\(base).\(suffix ?? "")" : base
        return DSHShareAttachment(.file(name: name, typeIdentifier: type.identifier, data: data))
    }

    private static func receive(
        _ start: (AsyncThrowingStream<DSHShareAttachment, Error>.Continuation) -> Progress
    ) async throws -> DSHShareAttachment {
        try Task.checkCancellation()
        let (stream, completion) = AsyncThrowingStream<DSHShareAttachment, Error>.makeStream()
        let progress = start(completion)
        defer { if progress.isFinished == false { progress.cancel() } }
        return try await withThrowingTaskGroup(of: DSHShareAttachment.self) { group in
            group.addTask {
                var values = stream.makeAsyncIterator()
                guard let value = try await values.next() else { throw CancellationError() }
                return value
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                throw DSHShareInboxError.captureTimedOut
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw CancellationError() }
            try Task.checkCancellation()
            return value
        }
    }
}

private extension AsyncThrowingStream<DSHShareAttachment, Error>.Continuation {
    func finish(result: Result<DSHShareAttachment, Error>) {
        switch result {
        case .success(let attachment):
            yield(attachment)
            finish()
        case .failure(let error):
            finish(throwing: error)
        }
    }
}
