import Foundation

#if os(iOS)
import Speech
import UniformTypeIdentifiers
#endif

extension NativeCapabilities {
    public func speechStatus(locale: Locale = .current) -> NativeCapabilityStatus {
        #if os(iOS)
        if let missing = missingUsageDescription(for: .speechTranscription) { return missing }
        let authorization = Self.speechAuthorizationStatus
        if authorization == .denied || authorization == .restricted { return authorization }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            return .unsupported
        }
        if authorization != .available { return authorization }
        return recognizer.isAvailable ? .available : .temporarilyUnavailable
        #else
        return .unsupported
        #endif
    }

    /// Invoke when the user selects a voice transcription action in the host.
    public func requestSpeechAuthorization(locale: Locale = .current) async throws -> NativeCapabilityStatus {
        let current = speechStatus(locale: locale)
        #if os(iOS)
        guard current == .requiresAuthorization else { return current }
        try Task.checkCancellation()
        let result = AsyncThrowingStream<Void, Error> { continuation in
            SFSpeechRecognizer.requestAuthorization { _ in
                continuation.yield(())
                continuation.finish()
            }
        }
        _ = try await receiveNativeValue(from: result, capability: .speechTranscription, timeoutSeconds: 60)
        return speechStatus(locale: locale)
        #else
        return current
        #endif
    }

    /// Transcribes a user-selected workspace audio file using an on-device speech model.
    public func transcribeAudio(
        _ path: String, in workspace: DSHWorkspace, locale: Locale = .current
    ) async throws -> String {
        let current = speechStatus(locale: locale)
        guard current == .available else { throw NativeCapabilityError.unavailable(.speechTranscription, current) }
        #if os(iOS)
        let suffix = (path as NSString).pathExtension
        guard !suffix.isEmpty, UTType(filenameExtension: suffix)?.conforms(to: .audio) == true else {
            throw NativeCapabilityError.invalidAudioFile
        }
        let data = try await workspace.read(path, maxBytes: 16 * 1024 * 1024)
        guard !data.isEmpty else { throw NativeCapabilityError.invalidAudioFile }
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("speech").appendingPathExtension(suffix)
        try data.write(to: audio, options: .completeFileProtection)
        return try await transcribePrivateAudioFile(at: audio, locale: locale)
        #else
        throw NativeCapabilityError.unavailable(.speechTranscription, .unsupported)
        #endif
    }

    #if os(iOS)
    /// The caller owns this bounded private temporary recording and its lifetime.
    func transcribePrivateAudioFile(at audio: URL, locale: Locale) async throws -> String {
        try Task.checkCancellation()
        let current = speechStatus(locale: locale)
        guard current == .available else { throw NativeCapabilityError.unavailable(.speechTranscription, current) }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition else {
            throw NativeCapabilityError.unavailable(.speechTranscription, .unsupported)
        }
        guard recognizer.isAvailable else {
            throw NativeCapabilityError.unavailable(.speechTranscription, .temporarilyUnavailable)
        }
        defer { withExtendedLifetime(recognizer) {} }
        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        let (result, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                continuation.yield(result.bestTranscription.formattedString)
                continuation.finish()
            } else if let error {
                continuation.finish(throwing: error)
            }
        }
        defer { task.cancel() }
        let transcript = try await receiveNativeValue(from: result, capability: .speechTranscription, timeoutSeconds: 45)
        let finalAuthorization = Self.speechAuthorizationStatus
        guard finalAuthorization == .available else {
            throw NativeCapabilityError.unavailable(.speechTranscription, finalAuthorization)
        }
        return transcript
    }

    private static var speechAuthorizationStatus: NativeCapabilityStatus {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return .available
        case .notDetermined: return .requiresAuthorization
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .unsupported
        }
    }
    #endif
}
