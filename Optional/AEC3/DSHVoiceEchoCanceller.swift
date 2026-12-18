import DSHAEC3
import Foundation

/// Filters explicitly supplied PCM. Hosts own playback, recording and permissions.
public final class DSHVoiceEchoCanceller: @unchecked Sendable {
    public enum SampleRate: Int32, Sendable {
        case hz16000 = 16_000
        case hz32000 = 32_000
        case hz48000 = 48_000
    }

    public enum Failure: Error, Equatable {
        case initializationFailed
        case invalidFrame
        case invalidDelay
        case processingFailed
    }

    public let sampleRate: SampleRate
    public var samplesPerFrame: Int { Int(sampleRate.rawValue) / 100 }

    // A processor owns mutable filter history. All calls are serialized here.
    private let processor: OpaquePointer
    private let lock = NSLock()

    public init(sampleRate: SampleRate) throws {
        self.sampleRate = sampleRate
        guard let processor = dsh_aec3_create(sampleRate.rawValue) else { throw Failure.initializationFailed }
        self.processor = processor
    }

    deinit { dsh_aec3_destroy(processor) }

    public func reset() throws {
        lock.lock()
        defer { lock.unlock() }
        guard dsh_aec3_reset(processor) == DSH_AEC3_OK else { throw Failure.processingFailed }
    }

    public func process(render: [Int16], capture: [Int16], delayMilliseconds: Int) throws -> [Int16] {
        guard render.count == samplesPerFrame, capture.count == samplesPerFrame else { throw Failure.invalidFrame }
        guard (0...500).contains(delayMilliseconds) else { throw Failure.invalidDelay }
        lock.lock()
        defer { lock.unlock() }
        var filtered = [Int16](repeating: 0, count: samplesPerFrame)
        let count = filtered.count
        let result = render.withUnsafeBufferPointer { render in
            capture.withUnsafeBufferPointer { capture in
                filtered.withUnsafeMutableBufferPointer { output in
                    dsh_aec3_process(processor, render.baseAddress, render.count, capture.baseAddress, capture.count,
                                     output.baseAddress, count, Int32(delayMilliseconds))
                }
            }
        }
        guard result == DSH_AEC3_OK else { throw Failure.processingFailed }
        return filtered
    }
}
