#if DSH_DISTRIBUTION_FEATURES
import DSHRuntime
import Foundation
import UIKit

@MainActor
enum StandaloneVoiceProbe {
    private struct Failure: Error {}
    private static let testText = String(repeating: "Simulator speech verification. ", count: 24)

    static func run(
        _ phase: StandaloneACPProbe.Phase, documents: URL,
        step: inout String, outcomes: inout [String: DSHValue]
    ) async throws {
        step = "wait-for-active-app"
        for _ in 0..<50 where UIApplication.shared.applicationState != .active {
            try await Task.sleep(for: .milliseconds(100))
        }
        guard UIApplication.shared.applicationState == .active else { throw Failure() }

        step = "find-installed-voice"
        guard let installed = NativeSpeechPlayer.availableVoices(language: "en-US").first else { throw Failure() }
        let voice = NativeSpeechVoiceSelection.identifier(installed.id)
        guard NativeSpeechPlayer.isVoiceAvailable(voice) else { throw Failure() }
        outcomes["installedVoiceAvailable"] = .bool(true)

        let player = NativeSpeechPlayer()
        defer { player.stop() }
        if phase == .voiceBackground {
            step = "wait-for-app-background"
            let playing = Task { try await player.speak(testText, voice: voice) }
            try await waitForPlayback(player)
            try Data().write(to: documents.appendingPathComponent("voice-background-ready"), options: .atomic)
            try await expectCancellation(of: playing)
            guard !player.isActive, UIApplication.shared.applicationState == .background else { throw Failure() }
            outcomes["systemBackgroundCancelledPlayback"] = .bool(true)
            return
        }

        step = "verify-microphone-denial"
        var beganRecording = false
        do {
            _ = try await NativeVoiceCapture().recordVoiceNote { phase in beganRecording = beganRecording || phase == .recording }
            throw Failure()
        } catch NativeVoiceCaptureError.microphoneDenied {
            guard !beganRecording, !NativeVoiceCapture.isActive else { throw Failure() }
            outcomes["deniedMicrophoneDidNotStartCapture"] = .bool(true)
        }

        step = "verify-stop-and-concurrent-speech"
        let stopping = Task { try await player.speak(testText, voice: voice) }
        try await waitForPlayback(player)
        do {
            try await player.speak("Concurrent speech verification.", voice: voice)
            throw Failure()
        } catch NativeSpeechPlayerError.busy {
            outcomes["rejectedConcurrentSpeech"] = .bool(true)
        }
        player.stop()
        try await expectCancellation(of: stopping)
        guard !player.isActive else { throw Failure() }
        outcomes["stoppedAndClearedPlayback"] = .bool(true)

        step = "verify-cancellation-and-completion"
        let cancelling = Task { try await player.speak(testText, voice: voice) }
        try await waitForPlayback(player)
        cancelling.cancel()
        try await expectCancellation(of: cancelling)
        guard !player.isActive else { throw Failure() }
        outcomes["taskCancellationClearedPlayback"] = .bool(true)
        try await player.speak("Speech verification complete.", voice: voice)
        guard !player.isActive else { throw Failure() }
        outcomes["systemCompletionCallbackClearedPlayback"] = .bool(true)
    }

    private static func waitForPlayback(_ player: NativeSpeechPlayer) async throws {
        for _ in 0..<100 {
            if player.isActive { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw Failure()
    }

    private static func expectCancellation(of task: Task<Void, Error>) async throws {
        do {
            try await task.value
            throw Failure()
        } catch is CancellationError {}
    }
}
#endif
