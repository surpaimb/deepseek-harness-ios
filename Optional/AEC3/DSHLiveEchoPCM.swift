#if os(iOS)
import AVFAudio
import Darwin
import Foundation
import Synchronization

/// One preallocated single-producer/single-consumer ring. Tap callbacks own the
/// producer state and the voice worker owns the consumer state.
@available(iOS 18.0, *)
final class DSHLivePCMQueue: @unchecked Sendable {
    private let frameSamples: Int
    private let capacity: Int
    private let data: UnsafeMutablePointer<Int16>
    private let clocks: UnsafeMutablePointer<Int64>
    private let pending: UnsafeMutablePointer<Int16>
    private let head = Atomic<UInt64>(0)
    private let tail = Atomic<UInt64>(0)
    private let interrupted = Atomic<Bool>(false)
    private var used = 0
    private var frameClock: Int64 = 0
    private var expectedClock: Int64?

    init(frameSamples: Int, capacity: Int = 64) {
        self.frameSamples = frameSamples
        self.capacity = capacity
        data = .allocate(capacity: frameSamples * capacity)
        clocks = .allocate(capacity: capacity)
        pending = .allocate(capacity: frameSamples)
        data.initialize(repeating: 0, count: frameSamples * capacity)
        clocks.initialize(repeating: 0, count: capacity)
        pending.initialize(repeating: 0, count: frameSamples)
    }

    deinit {
        data.deinitialize(count: frameSamples * capacity)
        clocks.deinitialize(count: capacity)
        pending.deinitialize(count: frameSamples)
        data.deallocate()
        clocks.deallocate()
        pending.deallocate()
    }

    var hasGap: Bool { interrupted.load(ordering: .acquiring) }

    var available: Int {
        Int(tail.load(ordering: .acquiring) &- head.load(ordering: .relaxed))
    }

    var nextClock: Int64? {
        let index = head.load(ordering: .relaxed)
        guard index != tail.load(ordering: .acquiring) else { return nil }
        return clocks[Int(index % UInt64(capacity))]
    }

    func append(_ buffer: AVAudioPCMBuffer, at time: AVAudioTime, rate: Int) {
        let channels = Int(buffer.format.channelCount)
        guard time.isHostTimeValid, buffer.format.sampleRate == Double(rate), (1...2).contains(channels),
              !buffer.format.isInterleaved, let data = buffer.floatChannelData else {
            interrupted.store(true, ordering: .releasing)
            return
        }
        let seconds = AVAudioTime.seconds(forHostTime: time.hostTime)
        let timestamp = Int64((seconds * Double(rate)).rounded())
        append(count: Int(buffer.frameLength), clock: timestamp) { index in
            let sample = channels == 1 ? data[0][index] : (data[0][index] + data[1][index]) * 0.5
            return sample.isFinite ? Int16(max(-32768, min(32767, sample * 32768))) : 0
        }
    }

    func append(count: Int, clock: Int64, sample: (Int) -> Int16) {
        guard (1...8192).contains(count), !hasGap else {
            if count != 0 { interrupted.store(true, ordering: .releasing) }
            return
        }
        let first = expectedClock ?? clock
        guard abs(first - clock) <= Int64(frameSamples * 2) else {
            interrupted.store(true, ordering: .releasing)
            return
        }
        expectedClock = first + Int64(count)
        for index in 0..<count {
            if used == 0 { frameClock = first + Int64(index) }
            pending[used] = sample(index)
            used += 1
            if used == frameSamples {
                let index = tail.load(ordering: .relaxed)
                guard index &- head.load(ordering: .acquiring) < UInt64(capacity) else {
                    interrupted.store(true, ordering: .releasing)
                    return
                }
                let offset = Int(index % UInt64(capacity))
                data.advanced(by: offset * frameSamples).update(from: pending, count: frameSamples)
                clocks[offset] = frameClock
                tail.store(index &+ 1, ordering: .releasing)
                used = 0
            }
        }
    }

    /// Consumer-only. Passing no pointer discards an older render frame.
    func pop(into destination: UnsafeMutablePointer<Int16>? = nil) {
        let index = head.load(ordering: .relaxed)
        guard index != tail.load(ordering: .acquiring) else { return }
        if let destination {
            destination.update(from: data.advanced(by: Int(index % UInt64(capacity)) * frameSamples), count: frameSamples)
        }
        head.store(index &+ 1, ordering: .releasing)
    }
}

/// Serial worker-side adapters. Render samples come from the playback mixer;
/// microphone frames use the same monotonic audio clock.
@available(iOS 18.0, *)
final class DSHLiveEchoPCM: @unchecked Sendable {
    enum Failure: Error { case audioGap }

    let rate: Int
    let render: DSHLivePCMQueue
    let capture: DSHLivePCMQueue
    private let filter: DSHVoiceEchoCanceller
    private var renderFrame: [Int16]
    private var captureFrame: [Int16]
    private let silence: [Int16]
    private let delayMilliseconds: Int
    private let referenceRequiredThrough = Atomic<Int64>(.min)
    private var missedRender = 0
    private(set) var matchedFrames = 0

    init(rate: DSHVoiceEchoCanceller.SampleRate, delayMilliseconds: Int) throws {
        filter = try DSHVoiceEchoCanceller(sampleRate: rate)
        self.rate = Int(rate.rawValue)
        self.delayMilliseconds = delayMilliseconds
        let frame = filter.samplesPerFrame
        render = DSHLivePCMQueue(frameSamples: frame)
        capture = DSHLivePCMQueue(frameSamples: frame)
        renderFrame = [Int16](repeating: 0, count: frame)
        captureFrame = renderFrame
        silence = renderFrame
    }

    func setPlayback(_ playing: Bool) {
        if playing {
            referenceRequiredThrough.store(.max, ordering: .releasing)
        } else if referenceRequiredThrough.load(ordering: .acquiring) == .max {
            // Capture already queued before Stop still belongs to playback.
            let seconds = AVAudioTime.seconds(forHostTime: mach_absolute_time())
            let now = Int64((seconds * Double(rate)).rounded())
            referenceRequiredThrough.store(now + Int64(rate / 25), ordering: .releasing)
        }
    }

    /// Leaves up to 40 ms of capture available for a late render callback.
    func drain(holdBack: Int = 4, consume: ([Int16]) throws -> Void) throws {
        guard !render.hasGap, !capture.hasGap else { throw Failure.audioGap }
        let tolerance = Int64(filter.samplesPerFrame / 2)
        let count = min(24, max(0, capture.available - holdBack))
        for _ in 0..<count {
            guard let voiceClock = capture.nextClock else { return }
            while let reference = render.nextClock, reference < voiceClock - tolerance { render.pop() }
            let matches = render.nextClock.map { abs($0 - voiceClock) <= tolerance } ?? false
            if matches {
                renderFrame.withUnsafeMutableBufferPointer { render.pop(into: $0.baseAddress) }
                matchedFrames += 1
            }
            if !matches, voiceClock <= referenceRequiredThrough.load(ordering: .acquiring) {
                capture.pop()
                missedRender += 1
                if missedRender >= 8 { throw Failure.audioGap }
                continue
            }
            missedRender = 0
            captureFrame.withUnsafeMutableBufferPointer { capture.pop(into: $0.baseAddress) }
            try consume(filter.process(render: matches ? renderFrame : silence, capture: captureFrame,
                                       delayMilliseconds: delayMilliseconds))
        }
    }
}
#endif
