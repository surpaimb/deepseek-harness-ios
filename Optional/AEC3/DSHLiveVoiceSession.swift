#if os(iOS)
import AVFAudio
import DSHRuntime
import Foundation
import Speech
import UIKit

/// A short foreground listen-and-playback turn. Only filtered audio is sent to
/// the on-device recognizer, and the owner decides whether to send the text.
@available(iOS 18.0, *)
@MainActor
public final class DSHLiveVoiceSession {
    public enum Phase: Equatable, Sendable { case authorizing, listening, finishing }
    public enum Failure: Error, Equatable {
        case busy, unsupportedRoute, interrupted, transcriptionTimedOut, playbackUnavailable, playbackTooLong
    }

    public static let maximumDuration: TimeInterval = 25
    private static var owner: UUID?
    private var active: Active?

    public init() {}

    public func listen(locale: Locale = .current, onPhase: @escaping (Phase) -> Void = { _ in }) async throws -> String {
        guard Self.owner == nil, !NativeVoiceCapture.isActive else { throw Failure.busy }
        let id = UUID()
        Self.owner = id
        defer { Self.owner = nil }
        onPhase(.authorizing)
        let capabilities = NativeCapabilities()
        let status = try await capabilities.requestSpeechAuthorization(locale: locale)
        guard status == .available else { throw NativeCapabilityError.unavailable(.speechTranscription, status) }
        try await NativeVoiceCapture.requestMicrophoneAuthorization()
        try Task.checkCancellation()
        guard UIApplication.shared.applicationState == .active else { throw NativeVoiceCaptureError.requiresForeground }
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.supportsOnDeviceRecognition,
              recognizer.isAvailable else { throw Failure.unsupportedRoute }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        let (results, result) = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let speech = recognizer.recognitionTask(with: request) { candidate, error in
            if let candidate, candidate.isFinal {
                result.yield(candidate.bestTranscription.formattedString)
                result.finish()
            } else if let error { result.finish(throwing: error) }
        }
        defer { speech.cancel(); withExtendedLifetime(recognizer) {} }
        let running = try Self.start(id: id, request: request, result: result, onPhase: onPhase)
        active = running
        installInterruptions(running)
        defer {
            closeAudio(running)
            running.worker.cancel()
            running.finishDeadline?.cancel()
            active = nil
        }
        running.captureDeadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.maximumDuration))
            if !Task.isCancelled { self?.stopListening() }
        }
        onPhase(.listening)
        return try await withTaskCancellationHandler {
            var iterator = results.makeAsyncIterator()
            let text = try await iterator.next()
            try Task.checkCancellation()
            guard SFSpeechRecognizer.authorizationStatus() == .authorized,
                  AVAudioApplication.shared.recordPermission == .granted else { throw Failure.interrupted }
            guard let text else { throw Failure.interrupted }
            return text
        } onCancel: {
            Task { @MainActor [weak self] in self?.interrupt(id) }
        }
    }

    public func stopListening() {
        guard let active, !active.ended else { return }
        closeAudio(active)
        active.onPhase(.finishing)
        active.worker.finish()
        active.finishDeadline = Task {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { active.result.finish(throwing: Failure.transcriptionTimedOut) }
        }
    }

    /// Speak the selected reply through the same mixer used as the AEC3 render reference.
    /// The speech request lives entirely inside this short foreground turn.
    public func speak(_ text: String) async throws {
        try Task.checkCancellation()
        guard let active, !active.ended, active.synthesizer == nil else { throw Failure.playbackUnavailable }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 1_024 else { throw Failure.playbackTooLong }
        let id = UUID()
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.usesApplicationAudioSession = true
        let accumulator = try DSHSpeechPCM(format: active.format)
        let (received, output) = AsyncThrowingStream<DSHSpeechPCM, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        active.synthesizer = synthesizer
        active.synthesisFinished = output
        active.playbackID = id
        let timeout = Task {
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { output.finish(throwing: Failure.playbackUnavailable) }
        }
        defer {
            timeout.cancel()
            if active.playbackID == id { stopPlayback() }
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: nil)
        synthesizer.write(utterance) { buffer in
            do {
                if try accumulator.append(buffer) {
                    output.yield(accumulator)
                    output.finish()
                }
            } catch { output.finish(throwing: error) }
        }
        var iterator = received.makeAsyncIterator()
        guard let speech = try await iterator.next(), !active.ended, active.playbackID == id else { throw CancellationError() }
        try Task.checkCancellation()
        timeout.cancel()
        synthesizer.stopSpeaking(at: .immediate)
        let (played, finished) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        active.playbackFinished = finished
        active.player.scheduleBuffer(speech.buffer, completionCallbackType: .dataPlayedBack) { _ in
            finished.yield(())
            finished.finish()
        }
        active.worker.setPlayback(true)
        active.player.play()
        var waiting = played.makeAsyncIterator()
        _ = await waiting.next()
        try Task.checkCancellation()
    }

    public func stopPlayback() {
        guard let active else { return }
        active.playbackID = nil
        active.player.stop()
        active.worker.setPlayback(false)
        active.synthesizer?.stopSpeaking(at: .immediate)
        active.synthesizer = nil
        active.synthesisFinished?.finish()
        active.synthesisFinished = nil
        active.playbackFinished?.finish()
        active.playbackFinished = nil
    }

    private final class Active {
        let id: UUID
        let engine: AVAudioEngine
        let player: AVAudioPlayerNode
        let render: AVAudioMixerNode
        let audio: AVAudioSession
        let previous: AudioSetup
        let format: AVAudioFormat
        let worker: DSHLiveAudioWorker
        let result: AsyncThrowingStream<String, Error>.Continuation
        let onPhase: (Phase) -> Void
        var ended = false
        var observers: [any NSObjectProtocol] = []
        var captureDeadline: Task<Void, Never>?
        var finishDeadline: Task<Void, Never>?
        var synthesizer: AVSpeechSynthesizer?
        var synthesisFinished: AsyncThrowingStream<DSHSpeechPCM, Error>.Continuation?
        var playbackID: UUID?
        var playbackFinished: AsyncStream<Void>.Continuation?

        init(id: UUID, engine: AVAudioEngine, player: AVAudioPlayerNode, render: AVAudioMixerNode,
             audio: AVAudioSession, previous: AudioSetup, format: AVAudioFormat, worker: DSHLiveAudioWorker,
             result: AsyncThrowingStream<String, Error>.Continuation, onPhase: @escaping (Phase) -> Void) {
            self.id = id
            self.engine = engine
            self.player = player
            self.render = render
            self.audio = audio
            self.previous = previous
            self.format = format
            self.worker = worker
            self.result = result
            self.onPhase = onPhase
        }
    }

    private struct AudioSetup {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
        let rate: Double

        init(_ audio: AVAudioSession) {
            category = audio.category
            mode = audio.mode
            options = audio.categoryOptions
            rate = audio.preferredSampleRate
        }

        func restore(_ audio: AVAudioSession, deactivate: Bool = true) {
            if deactivate { try? audio.setActive(false, options: .notifyOthersOnDeactivation) }
            try? audio.setCategory(category, mode: mode, options: options)
            if rate > 0 { try? audio.setPreferredSampleRate(rate) }
        }
    }

    private static func start(id: UUID, request: SFSpeechAudioBufferRecognitionRequest,
                              result: AsyncThrowingStream<String, Error>.Continuation,
                              onPhase: @escaping (Phase) -> Void) throws -> Active {
        let audio = AVAudioSession.sharedInstance()
        let previous = AudioSetup(audio)
        let engine = AVAudioEngine()
        var activated = false
        var installed = false
        let render = AVAudioMixerNode()
        do {
            try audio.setCategory(.playAndRecord, mode: .default, options: .defaultToSpeaker)
            try? audio.setPreferredSampleRate(48_000)
            try audio.setActive(true)
            activated = true
            let input = engine.inputNode
            let hardware = input.outputFormat(forBus: 0)
            guard audio.isInputAvailable, (1...2).contains(hardware.channelCount),
                  hardware.commonFormat == .pcmFormatFloat32, !hardware.isInterleaved,
                  [16_000.0, 32_000.0, 48_000.0].contains(hardware.sampleRate),
                  let rate = DSHVoiceEchoCanceller.SampleRate(rawValue: Int32(hardware.sampleRate)),
                  let format = AVAudioFormat(standardFormatWithSampleRate: hardware.sampleRate, channels: 1) else {
                throw Failure.unsupportedRoute
            }
            let milliseconds = ((audio.inputLatency + audio.outputLatency + audio.ioBufferDuration) * 1_000).rounded()
            guard milliseconds.isFinite, (0...500).contains(milliseconds) else { throw Failure.unsupportedRoute }
            let delay = Int(milliseconds)
            let echo = try DSHLiveEchoPCM(rate: rate, delayMilliseconds: delay)
            let worker = try DSHLiveAudioWorker(echo: echo, format: format, request: request) { result.finish(throwing: $0) }
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.attach(render)
            engine.connect(player, to: render, format: format)
            engine.connect(render, to: engine.mainMixerNode, format: format)
            input.installTap(onBus: 0, bufferSize: 960, format: nil) { buffer, time in
                echo.capture.append(buffer, at: time, rate: echo.rate)
            }
            render.installTap(onBus: 0, bufferSize: 960, format: nil) { buffer, time in
                echo.render.append(buffer, at: time, rate: echo.rate)
            }
            installed = true
            engine.prepare()
            try engine.start()
            worker.start()
            return Active(id: id, engine: engine, player: player, render: render, audio: audio, previous: previous,
                          format: format, worker: worker, result: result, onPhase: onPhase)
        } catch {
            if installed {
                engine.stop()
                engine.inputNode.removeTap(onBus: 0)
                render.removeTap(onBus: 0)
            }
            previous.restore(audio, deactivate: activated)
            throw error
        }
    }

    private func installInterruptions(_ active: Active) {
        let center = NotificationCenter.default
        let id = active.id
        let names: [Notification.Name] = [UIApplication.didEnterBackgroundNotification,
            AVAudioSession.mediaServicesWereLostNotification, AVAudioSession.routeChangeNotification,
            .AVAudioEngineConfigurationChange]
        active.observers = names.map { name in
            center.addObserver(forName: name, object: name == .AVAudioEngineConfigurationChange ? active.engine : nil, queue: .main) { [weak self] event in
                if name == AVAudioSession.routeChangeNotification,
                   event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.categoryChange.rawValue { return }
                Task { @MainActor in self?.interrupt(id) }
            }
        }
        active.observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
            [weak self] note in
            guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in self?.interrupt(id) }
        })
    }

    private func interrupt(_ id: UUID) {
        guard let active, active.id == id else { return }
        closeAudio(active)
        active.result.finish(throwing: Failure.interrupted)
    }

    private func closeAudio(_ active: Active) {
        guard !active.ended else { return }
        active.ended = true
        active.captureDeadline?.cancel()
        for item in active.observers { NotificationCenter.default.removeObserver(item) }
        active.observers = []
        stopPlayback()
        active.engine.stop()
        active.engine.inputNode.removeTap(onBus: 0)
        active.render.removeTap(onBus: 0)
        active.previous.restore(active.audio)
    }
}

@available(iOS 18.0, *)
private final class DSHLiveAudioWorker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dev.dshruntime.voice-processing", qos: .userInitiated)
    private let timer: DispatchSourceTimer
    private let echo: DSHLiveEchoPCM
    private let request: SFSpeechAudioBufferRecognitionRequest
    private let speechBuffer: AVAudioPCMBuffer
    private let onError: @Sendable (Error) -> Void
    private var pending = 0

    init(echo: DSHLiveEchoPCM, format: AVAudioFormat, request: SFSpeechAudioBufferRecognitionRequest,
         onError: @escaping @Sendable (Error) -> Void) throws {
        self.echo = echo
        self.request = request
        self.onError = onError
        guard let floatBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(echo.rate / 25)) else {
            throw DSHLiveVoiceSession.Failure.unsupportedRoute
        }
        speechBuffer = floatBuffer
        timer = DispatchSource.makeTimerSource(queue: queue)
        timer.activate()
    }

    deinit { timer.cancel() }

    func start() {
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(2))
    }

    func cancel() { timer.cancel() }

    func setPlayback(_ playing: Bool) { echo.setPlayback(playing) }

    func finish() {
        timer.cancel()
        queue.async {
            do {
                while self.echo.capture.available > 0 { try self.echo.drain(holdBack: 0, consume: self.append) }
                self.flush()
                self.request.endAudio()
            } catch { self.onError(error) }
        }
    }

    private func tick() {
        do { try echo.drain(consume: append) }
        catch { timer.cancel(); onError(error) }
    }

    private func append(_ samples: [Int16]) throws {
        guard let channel = speechBuffer.floatChannelData?[0] else { throw DSHLiveVoiceSession.Failure.unsupportedRoute }
        for (index, sample) in samples.enumerated() { channel[pending + index] = Float(sample) / 32_768 }
        pending += samples.count
        if pending == Int(speechBuffer.frameCapacity) { flush() }
    }

    private func flush() {
        guard pending > 0 else { return }
        speechBuffer.frameLength = AVAudioFrameCount(pending)
        request.append(speechBuffer)
        pending = 0
    }
}

@available(iOS 18.0, *)
private final class DSHSpeechPCM: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    private let lock = NSLock()
    private var converter: AVAudioConverter?
    private var complete = false

    init(format: AVAudioFormat) throws {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate * 8)) else {
            throw DSHLiveVoiceSession.Failure.playbackUnavailable
        }
        self.buffer = buffer
    }

    /// Speech synthesis callbacks are separate from the hardware taps.
    func append(_ audio: AVAudioBuffer) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !complete, let input = audio as? AVAudioPCMBuffer else { return false }
        if input.frameLength == 0 {
            complete = true
            guard buffer.frameLength > 0 else { throw DSHLiveVoiceSession.Failure.playbackUnavailable }
            return true
        }
        guard input.frameLength <= 16_384, (8_000...96_000).contains(input.format.sampleRate),
              (1...2).contains(input.format.channelCount) else { throw DSHLiveVoiceSession.Failure.playbackUnavailable }
        if converter == nil { converter = AVAudioConverter(from: input.format, to: buffer.format); converter?.primeMethod = .none }
        guard let converter, converter.inputFormat == input.format else { throw DSHLiveVoiceSession.Failure.playbackUnavailable }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * buffer.format.sampleRate / input.format.sampleRate) + 32)
        guard let resampled = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: capacity) else {
            throw DSHLiveVoiceSession.Failure.playbackUnavailable
        }
        let supply = OneInput(input)
        var failure: NSError?
        let converted = converter.convert(to: resampled, error: &failure) { _, status in
            supply.read(status)
        }
        guard converted != .error, let source = resampled.floatChannelData?[0], let target = buffer.floatChannelData?[0] else {
            throw failure ?? DSHLiveVoiceSession.Failure.playbackUnavailable as NSError
        }
        let count = min(resampled.frameLength, buffer.frameCapacity - buffer.frameLength)
        target.advanced(by: Int(buffer.frameLength)).update(from: source, count: Int(count))
        buffer.frameLength += count
        complete = buffer.frameLength == buffer.frameCapacity
        return complete
    }

    private final class OneInput: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        func read(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioPCMBuffer? {
            let supplied = buffer
            buffer = nil
            status.pointee = supplied == nil ? .noDataNow : .haveData
            return supplied
        }
    }
}
#endif
