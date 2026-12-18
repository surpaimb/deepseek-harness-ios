import AVFAudio
import Foundation

#if os(iOS)
import UIKit
#endif

public struct NativeSpeechVoice: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let language: String
}

public enum NativeSpeechVoiceSelection: Equatable, Sendable {
    case system
    /// A BCP 47 language tag such as zh-CN or zh.
    case language(String)
    case identifier(String)
}

public enum NativeSpeechPlayerError: Error, Equatable, LocalizedError, Sendable {
    case emptyText
    case invalidRate
    case voiceUnavailable
    case busy
    case interrupted

    public var errorDescription: String? {
        switch self {
        case .emptyText: return "Select text to read aloud."
        case .invalidRate: return "Choose a speech rate in the system's supported range."
        case .voiceUnavailable: return "The selected speech voice is unavailable."
        case .busy: return "Stop the current speech before starting another."
        case .interrupted: return "The system interrupted speech playback."
        }
    }
}

/// Reads user-selected text through the platform speech synthesizer.
@MainActor
public final class NativeSpeechPlayer {
    public static var supportedRates: ClosedRange<Float> {
        AVSpeechUtteranceMinimumSpeechRate...AVSpeechUtteranceMaximumSpeechRate
    }

    public static var defaultRate: Float { AVSpeechUtteranceDefaultSpeechRate }

    public static func availableVoices(language: String? = nil) -> [NativeSpeechVoice] {
        systemVoices(language: language).map {
            NativeSpeechVoice(id: $0.identifier, name: $0.name, language: $0.language)
        }
    }

    public static func isVoiceAvailable(_ selection: NativeSpeechVoiceSelection = .system) -> Bool {
        voice(for: selection) != nil
    }

    public var isActive: Bool { playback != nil }

    private struct Playback {
        let id: UUID
        let synthesizer: AVSpeechSynthesizer
        let delegate: SpeechCompletionDelegate
        let continuation: CheckedContinuation<Void, Error>
        let backgroundObserver: (any NSObjectProtocol)?
    }

    private var playback: Playback?

    public init() {}

    /// Returns after the selected text finishes. Cancel the task or call stop() to end speech immediately.
    public func speak(
        _ text: String, voice selection: NativeSpeechVoiceSelection = .system, rate: Float? = nil
    ) async throws {
        try Task.checkCancellation()
        guard playback == nil else { throw NativeSpeechPlayerError.busy }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw NativeSpeechPlayerError.emptyText }
        let speed = rate ?? Self.defaultRate
        guard Self.supportedRates.contains(speed) else { throw NativeSpeechPlayerError.invalidRate }
        guard let voice = Self.voice(for: selection) else { throw NativeSpeechPlayerError.voiceUnavailable }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = speed
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let synthesizer = AVSpeechSynthesizer()
                let delegate = SpeechCompletionDelegate { [weak self] interrupted in
                    Task { @MainActor in
                        self?.complete(id, error: interrupted ? NativeSpeechPlayerError.interrupted : nil)
                    }
                }
                #if os(iOS)
                synthesizer.usesApplicationAudioSession = false
                let observer = NotificationCenter.default.addObserver(
                    forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.complete(id, error: CancellationError(), stop: true) }
                }
                #else
                let observer: (any NSObjectProtocol)? = nil
                #endif
                synthesizer.delegate = delegate
                playback = Playback(id: id, synthesizer: synthesizer, delegate: delegate,
                                    continuation: continuation, backgroundObserver: observer)
                synthesizer.speak(utterance)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.complete(id, error: CancellationError(), stop: true) }
        }
        try Task.checkCancellation()
    }

    public func stop() {
        guard let playback else { return }
        complete(playback.id, error: CancellationError(), stop: true)
    }

    private func complete(_ id: UUID, error: Error?, stop: Bool = false) {
        guard let playback, playback.id == id else { return }
        self.playback = nil
        playback.synthesizer.delegate = nil
        if let observer = playback.backgroundObserver { NotificationCenter.default.removeObserver(observer) }
        if stop { playback.synthesizer.stopSpeaking(at: .immediate) }
        if let error { playback.continuation.resume(throwing: error) }
        else { playback.continuation.resume() }
    }

    private static func voice(for selection: NativeSpeechVoiceSelection) -> AVSpeechSynthesisVoice? {
        switch selection {
        case .system:
            return AVSpeechSynthesisVoice(language: nil) ?? systemVoices().first
        case .identifier(let id):
            return AVSpeechSynthesisVoice(identifier: id)
        case .language(let language):
            let candidates = systemVoices(language: language)
            let tag = normalizedLanguage(language)
            return candidates.first(where: { normalizedLanguage($0.language) == tag }) ?? candidates.first
        }
    }

    private static func systemVoices(language: String? = nil) -> [AVSpeechSynthesisVoice] {
        let tag = language.map(normalizedLanguage)
        return AVSpeechSynthesisVoice.speechVoices().filter { voice in
            guard let tag else { return true }
            let voiceTag = normalizedLanguage(voice.language)
            return voiceTag == tag || voiceTag.hasPrefix(tag + "-")
        }.sorted { ($0.language, $0.name, $0.identifier) < ($1.language, $1.name, $1.identifier) }
    }

    private static func normalizedLanguage(_ tag: String) -> String {
        tag.replacingOccurrences(of: "_", with: "-").lowercased()
    }
}

private final class SpeechCompletionDelegate: NSObject, AVSpeechSynthesizerDelegate {
    let finish: @Sendable (Bool) -> Void

    init(finish: @escaping @Sendable (Bool) -> Void) {
        self.finish = finish
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finish(false)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finish(true)
    }
}
