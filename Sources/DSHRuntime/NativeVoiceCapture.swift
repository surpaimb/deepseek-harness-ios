#if os(iOS)
import AVFAudio
import Foundation
import UIKit

public enum NativeVoiceCaptureError: Error, Equatable, Sendable {
    case busy
    case requiresForeground
    case missingMicrophoneUsageDescription
    case microphoneDenied
    case microphoneUnavailable
    case couldNotRecord
    case interrupted
    case timedOut
    case invalidRecording
}

/// Captures one user-initiated clip for local transcription or a voice-note draft.
/// The host cancels the owning task when its recording UI is dismissed.
@available(iOS 17.0, *)
@MainActor
public final class NativeVoiceCapture {
    public enum Phase: Equatable, Sendable { case authorizing, recording, transcribing }
    public enum NotePhase: Equatable, Sendable { case authorizing, recording, preparing }

    public static let maximumDuration = TimeInterval(DSHVoiceNoteRecording.maximumSeconds)
    public static var isActive: Bool { activeID != nil }
    private static var activeID: UUID?
    private static var clearedPreviousRecordings = false

    private enum Purpose {
        case transcription(Locale), voiceNote

        var filename: String {
            switch self {
            case .transcription: "voice.m4a"
            case .voiceNote: "voice.caf"
            }
        }

        var settings: [String: Any] {
            switch self {
            case .transcription:
                [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                 AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000]
            case .voiceNote: DSHVoiceNoteRecording.settings
            }
        }
    }

    private struct AudioConfiguration {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions

        init(session: AVAudioSession) {
            category = session.category
            mode = session.mode
            options = session.categoryOptions
        }

        func restore(_ session: AVAudioSession) {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(category, mode: mode, options: options)
        }
    }

    private struct Recording {
        let id: UUID
        let input: AVAudioRecorder
        let delegate: RecorderDelegate
        let audioSession: AVAudioSession
        let previousConfiguration: AudioConfiguration
        let continuation: CheckedContinuation<Void, Error>
        let observations: [any NSObjectProtocol]
        let deadline: Task<Void, Never>
    }

    private let capabilities = NativeCapabilities()
    private var recording: Recording?

    public init() {}

    /// Starts only while the app is foregrounded and after verifying both system permissions.
    /// The recorder stops automatically at the clip limit. This call returns the recognized text.
    public func record(locale: Locale = .current, onPhase: (Phase) -> Void = { _ in }) async throws -> String {
        try await capture(.transcription(locale), authorizing: { onPhase(.authorizing) }, recording: { onPhase(.recording) }) { file in
            onPhase(.transcribing)
            return try await self.capabilities.transcribePrivateAudioFile(at: file, locale: locale)
        }
    }

    /// Records one local clip using microphone permission. The host presents the draft before saving it.
    public func recordVoiceNote(onPhase: (NotePhase) -> Void = { _ in }) async throws -> DSHVoiceNoteStore.Draft {
        try await capture(.voiceNote, authorizing: { onPhase(.authorizing) }, recording: { onPhase(.recording) }) { file in
            onPhase(.preparing)
            let preparation = Task.detached(priority: .userInitiated) { try DSHVoiceNoteRecording.draft(from: file) }
            return try await withTaskCancellationHandler {
                do { return try await preparation.value }
                catch is CancellationError { throw CancellationError() }
                catch { throw NativeVoiceCaptureError.invalidRecording }
            } onCancel: { preparation.cancel() }
        }
    }

    private func capture<Value>(_ purpose: Purpose, authorizing: () -> Void, recording: () -> Void,
                                finish: @MainActor (URL) async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard Self.activeID == nil else { throw NativeVoiceCaptureError.busy }
        try Self.requireRecordingEnvironment()
        guard let description = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String,
              !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeVoiceCaptureError.missingMicrophoneUsageDescription
        }
        guard AVAudioApplication.shared.recordPermission != .denied else { throw NativeVoiceCaptureError.microphoneDenied }
        let id = UUID()
        Self.activeID = id
        defer { Self.activeID = nil }
        authorizing()
        if case .transcription(let locale) = purpose {
            let speech = try await capabilities.requestSpeechAuthorization(locale: locale)
            guard speech == .available else { throw NativeCapabilityError.unavailable(.speechTranscription, speech) }
        }
        try await Self.requestMicrophoneAuthorization()
        try Self.requireRecordingEnvironment()

        let folder = try Self.recordingFolder(id)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(purpose.filename)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                do {
                    try Task.checkCancellation()
                    try startRecording(id: id, at: file, settings: purpose.settings, continuation: continuation)
                    recording()
                } catch { continuation.resume(throwing: error) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.completeRecording(id, error: CancellationError()) }
        }

        try Task.checkCancellation()
        try Self.requireRecordingEnvironment()
        guard AVAudioApplication.shared.recordPermission == .granted else { throw NativeVoiceCaptureError.microphoneDenied }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard (1...DSHVoiceNoteRecording.maximumFileBytes).contains(size) else { throw NativeVoiceCaptureError.invalidRecording }
        let value = try await finish(file)
        try Task.checkCancellation()
        try Self.requireRecordingEnvironment()
        return value
    }

    /// Completes the clip. Cancel the owning task to discard the clip.
    public func stopRecording() {
        if let recording { completeRecording(recording.id) }
    }

    /// Acquires permission for an explicit host capture action. Opening the audio route remains the host's responsibility.
    public static func requestMicrophoneAuthorization() async throws {
        try Task.checkCancellation()
        try requireRecordingEnvironment()
        guard let description = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String,
              !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativeVoiceCaptureError.missingMicrophoneUsageDescription
        }
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return
        case .denied: throw NativeVoiceCaptureError.microphoneDenied
        default: break
        }
        let (values, continuation) = AsyncStream<Bool>.makeStream()
        AVAudioApplication.requestRecordPermission { granted in
            continuation.yield(granted)
            continuation.finish()
        }
        var pending = values.makeAsyncIterator()
        let allowed = await pending.next() ?? false
        try Task.checkCancellation()
        guard allowed, AVAudioApplication.shared.recordPermission == .granted else {
            throw NativeVoiceCaptureError.microphoneDenied
        }
    }

    private static func requireRecordingEnvironment() throws {
        guard UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
            throw NativeVoiceCaptureError.requiresForeground
        }
    }

    private static func recordingFolder(_ id: UUID) throws -> URL {
        let manager = FileManager.default
        let root = URL.temporaryDirectory.appendingPathComponent("DSHVoiceCapture", isDirectory: true)
        if !clearedPreviousRecordings {
            if manager.fileExists(atPath: root.path) { try manager.removeItem(at: root) }
            clearedPreviousRecordings = true
        }
        let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete])
        return folder
    }

    private func startRecording(id: UUID, at file: URL, settings: [String: Any],
                                continuation: CheckedContinuation<Void, Error>) throws {
        let session = AVAudioSession.sharedInstance()
        let previous = AudioConfiguration(session: session)
        do {
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            guard session.isInputAvailable else { throw NativeVoiceCaptureError.microphoneUnavailable }
            let input = try AVAudioRecorder(url: file, settings: settings)
            let delegate = RecorderDelegate { [weak self] success in
                Task { @MainActor in
                    self?.completeRecording(id, error: success ? nil : NativeVoiceCaptureError.couldNotRecord)
                }
            }
            input.delegate = delegate
            guard input.prepareToRecord() else { throw NativeVoiceCaptureError.couldNotRecord }
            try FileManager.default.setAttributes([.posixPermissions: 0o600, .protectionKey: FileProtectionType.complete],
                                                  ofItemAtPath: file.path)
            guard input.record(forDuration: Self.maximumDuration) else {
                throw NativeVoiceCaptureError.couldNotRecord
            }
            let deadline = Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.maximumDuration + 2))
                guard !Task.isCancelled else { return }
                self?.completeRecording(id, error: NativeVoiceCaptureError.timedOut)
            }
            recording = Recording(id: id, input: input, delegate: delegate, audioSession: session,
                                  previousConfiguration: previous, continuation: continuation,
                                  observations: watchInterruptions(id), deadline: deadline)
        } catch {
            previous.restore(session)
            throw error
        }
    }

    private func watchInterruptions(_ id: UUID) -> [any NSObjectProtocol] {
        let center = NotificationCenter.default
        let interruptions = center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
            [weak self] notification in
            guard notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { self?.completeRecording(id, error: NativeVoiceCaptureError.interrupted) }
        }
        let route = center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) {
            [weak self] notification in
            let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard reason == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue ||
                    reason == AVAudioSession.RouteChangeReason.noSuitableRouteForCategory.rawValue else { return }
            MainActor.assumeIsolated { self?.completeRecording(id, error: NativeVoiceCaptureError.interrupted) }
        }
        let stopNotifications = [UIApplication.didEnterBackgroundNotification,
                                 UIApplication.protectedDataWillBecomeUnavailableNotification,
                                 AVAudioSession.mediaServicesWereLostNotification]
            .map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.completeRecording(id, error: NativeVoiceCaptureError.interrupted) }
                }
            }
        return [interruptions, route] + stopNotifications
    }

    private func completeRecording(_ id: UUID, error: Error? = nil) {
        guard let recording, recording.id == id else { return }
        self.recording = nil
        recording.deadline.cancel()
        for observation in recording.observations { NotificationCenter.default.removeObserver(observation) }
        recording.input.delegate = nil
        recording.input.stop()
        recording.previousConfiguration.restore(recording.audioSession)
        if let error { recording.continuation.resume(throwing: error) }
        else { recording.continuation.resume() }
    }
}

private final class RecorderDelegate: NSObject, AVAudioRecorderDelegate {
    let didFinish: @Sendable (Bool) -> Void

    init(didFinish: @escaping @Sendable (Bool) -> Void) { self.didFinish = didFinish }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully: Bool) {
        didFinish(successfully)
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        didFinish(false)
    }
}
#endif
