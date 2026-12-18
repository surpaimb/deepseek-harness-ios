#if os(iOS) || os(macOS)
import AVFoundation
import Foundation

#if os(iOS)
import UIKit
#endif

/// Plays a selected recording draft or stored voice note in response to an explicit play action.
@MainActor
public final class DSHVoiceNotePlayer {
    public enum Failure: LocalizedError, Sendable {
        case busy, unavailable, interrupted

        public var errorDescription: String? {
            switch self {
            case .busy: "Stop the current voice note before playing another."
            case .unavailable: "The current audio output could not play this voice note."
            case .interrupted: "The system interrupted voice-note playback."
            }
        }
    }

    public var isPlaying: Bool { playback != nil }
    private var playback: Playback?

    private struct Playback {
        let id: UUID
        let player: AVAudioPlayer
        let delegate: CompletionDelegate
        let continuation: CheckedContinuation<Void, any Error>
        let observers: [any NSObjectProtocol]
        let deadline: Task<Void, Never>
    }

    public init() {}

    /// Ends when playback finishes. Cancellation, backgrounding, and audio interruptions stop playback.
    public func play(_ clip: DSHVoiceNoteStore.Clip) async throws {
        try await play(clip.wav, duration: clip.note.duration)
    }

    public func play(_ draft: DSHVoiceNoteStore.Draft) async throws {
        try await play(draft.wav, duration: draft.duration)
    }

    private func play(_ wav: Data, duration: TimeInterval) async throws {
        try Task.checkCancellation()
        guard playback == nil else { throw Failure.busy }
        #if os(iOS)
        guard UIApplication.shared.applicationState == .active, UIApplication.shared.isProtectedDataAvailable else {
            throw Failure.unavailable
        }
        #endif
        let player = try AVAudioPlayer(data: wav, fileTypeHint: AVFileType.wav.rawValue)
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                let delegate = CompletionDelegate { [weak self] success in
                    Task { @MainActor [weak self] in
                        self?.complete(id, error: success ? nil : Failure.interrupted)
                    }
                }
                let deadline = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: UInt64((duration + 3) * 1_000_000_000)) }
                    catch { return }
                    self?.complete(id, error: Failure.interrupted)
                }
                playback = Playback(id: id, player: player, delegate: delegate, continuation: continuation,
                                    observers: interruptions(for: id), deadline: deadline)
                player.delegate = delegate
                if !player.prepareToPlay() || !player.play() { complete(id, error: Failure.unavailable) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.complete(id, error: CancellationError()) }
        }
    }

    public func stop() {
        if let playback { complete(playback.id, error: CancellationError()) }
    }

    private func complete(_ id: UUID, error: (any Error)?) {
        guard let active = playback, active.id == id else { return }
        playback = nil
        active.deadline.cancel()
        active.player.delegate = nil
        active.player.stop()
        for observer in active.observers { NotificationCenter.default.removeObserver(observer) }
        if let error { active.continuation.resume(throwing: error) }
        else { active.continuation.resume() }
    }

    private func interruptions(for id: UUID) -> [any NSObjectProtocol] {
        #if os(iOS)
        let center = NotificationCenter.default
        return [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.complete(id, error: CancellationError()) }
            },
            center.addObserver(forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.complete(id, error: CancellationError()) }
            },
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
                guard (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ==
                        AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { self?.complete(id, error: Failure.interrupted) }
            },
        ]
        #else
        return []
        #endif
    }
}

private final class CompletionDelegate: NSObject, AVAudioPlayerDelegate, @unchecked Sendable {
    let finish: @Sendable (Bool) -> Void
    init(_ finish: @escaping @Sendable (Bool) -> Void) { self.finish = finish }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) { finish(flag) }
    func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) { finish(false) }
}
#endif
