import Foundation

@main
struct SpeechSmoke {
    private struct CheckFailed: Error, LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    @MainActor
    static func main() async throws {
        let player = NativeSpeechPlayer()
        let voices = NativeSpeechPlayer.availableVoices()
        if let voice = voices.first {
            guard NativeSpeechPlayer.isVoiceAvailable(.identifier(voice.id)),
                  NativeSpeechPlayer.availableVoices(language: voice.language).contains(voice) else {
                throw CheckFailed("The system voice catalog and explicit voice lookup disagree.")
            }
        }
        guard !NativeSpeechPlayer.isVoiceAvailable(.language("zxx-testno")),
              !NativeSpeechPlayer.isVoiceAvailable(.identifier("dev.dshruntime.missing-voice")) else {
            throw CheckFailed("An unavailable language or identifier was accepted.")
        }

        try await expect(.emptyText) { try await player.speak(" \n ") }
        try await expect(.invalidRate) { try await player.speak("A test", rate: .nan) }
        try await expect(.voiceUnavailable) { try await player.speak("A test", voice: .language("zxx-testno")) }

        let cancelled = Task { try await player.speak("Cancelled before speech begins.") }
        cancelled.cancel()
        do {
            try await cancelled.value
            throw CheckFailed("A cancelled task completed successfully.")
        } catch is CancellationError {}
        player.stop()
        guard !player.isActive else { throw CheckFailed("Playback state was retained after cancellation.") }
        print("Speech validation passed. System voice identifiers: \(voices.count).")
    }

    @MainActor
    private static func expect(
        _ error: NativeSpeechPlayerError,
        operation: @MainActor () async throws -> Void
    ) async throws {
        do {
            try await operation()
            throw CheckFailed("The requested error did not occur.")
        } catch let actual as NativeSpeechPlayerError where actual == error {}
    }
}
