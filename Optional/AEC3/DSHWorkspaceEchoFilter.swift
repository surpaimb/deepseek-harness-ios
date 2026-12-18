import DSHRuntime
import Foundation

/// Processes two aligned, locally selected mono PCM WAV tracks within one workspace.
public struct DSHWorkspaceEchoFilter: Sendable {
    public enum Failure: LocalizedError {
        case unsupportedWAV, incompatibleTracks

        public var errorDescription: String? {
            switch self {
            case .unsupportedWAV: "请选择 60 秒以内、16/32/48 kHz 的单声道 16-bit PCM WAV。"
            case .incompatibleTracks: "参考和采集音频的采样率与帧数须相同。"
            }
        }
    }

    public static let inputLimit = 6 * 1024 * 1024
    private let workspace: DSHWorkspace

    public init(workspace: DSHWorkspace) { self.workspace = workspace }

    public func filter(renderPath: String, capturePath: String, delayMilliseconds: Int) async throws -> String {
        let render = try await workspace.read(renderPath, maxBytes: Self.inputLimit)
        let capture = try await workspace.read(capturePath, maxBytes: Self.inputLimit)
        let processing = Task.detached(priority: .userInitiated) {
            try Self.filter(render: render, capture: capture, delayMilliseconds: delayMilliseconds)
        }
        let result = try await withTaskCancellationHandler {
            try await processing.value
        } onCancel: {
            processing.cancel()
        }
        try Task.checkCancellation()
        try await workspace.createDirectory("echo-results")
        let path = "echo-results/\(UUID().uuidString.lowercased()).wav"
        try await workspace.write(result, to: path)
        return path
    }

    static func filter(render: Data, capture: Data, delayMilliseconds: Int) throws -> Data {
        let reference = try PCMTrack(render)
        let recorded = try PCMTrack(capture)
        guard reference.rate == recorded.rate, reference.samples.count == recorded.samples.count else {
            throw Failure.incompatibleTracks
        }
        let echo = try DSHVoiceEchoCanceller(sampleRate: reference.rate)
        let frameLength = echo.samplesPerFrame
        var result: [Int16] = []
        result.reserveCapacity(recorded.samples.count)
        for start in stride(from: 0, to: recorded.samples.count, by: frameLength) {
            try Task.checkCancellation()
            let end = min(start + frameLength, recorded.samples.count)
            let count = end - start
            var referenceFrame = Array(reference.samples[start..<end])
            var captureFrame = Array(recorded.samples[start..<end])
            let padding = repeatElement(Int16(0), count: frameLength - count)
            referenceFrame.append(contentsOf: padding)
            captureFrame.append(contentsOf: padding)
            let filtered = try echo.process(render: referenceFrame, capture: captureFrame, delayMilliseconds: delayMilliseconds)
            result.append(contentsOf: filtered.prefix(count))
        }
        return PCMTrack.encode(samples: result, rate: recorded.rate)
    }

    struct PCMTrack {
        let rate: DSHVoiceEchoCanceller.SampleRate
        let samples: [Int16]

        init(_ data: Data) throws {
            let parsed = try data.withUnsafeBytes { bytes -> (DSHVoiceEchoCanceller.SampleRate, [Int16]) in
                func fourCC(_ at: Int) -> String { String(decoding: bytes[at..<(at + 4)], as: UTF8.self) }
                func uint16(_ at: Int) -> UInt16 { UInt16(bytes[at]) | UInt16(bytes[at + 1]) << 8 }
                func uint32(_ at: Int) -> UInt32 { UInt32(uint16(at)) | UInt32(uint16(at + 2)) << 16 }

                guard bytes.count >= 44, fourCC(0) == "RIFF", fourCC(8) == "WAVE",
                      Int(uint32(4)) == bytes.count - 8 else { throw Failure.unsupportedWAV }
                var rate: DSHVoiceEchoCanceller.SampleRate?
                var payload: Range<Int>?
                var offset = 12
                var chunks = 0
                while offset <= bytes.count - 8 {
                    chunks += 1
                    let size = Int(uint32(offset + 4))
                    let start = offset + 8
                    let end = start + size
                    guard chunks <= 128, end <= bytes.count else { throw Failure.unsupportedWAV }
                    switch fourCC(offset) {
                    case "fmt ":
                        guard rate == nil, size >= 16, uint16(start) == 1, uint16(start + 2) == 1,
                              uint16(start + 12) == 2, uint16(start + 14) == 16,
                              let candidate = DSHVoiceEchoCanceller.SampleRate(rawValue: Int32(bitPattern: uint32(start + 4))),
                              uint32(start + 8) == UInt32(candidate.rawValue) * 2 else { throw Failure.unsupportedWAV }
                        rate = candidate
                    case "data":
                        guard payload == nil, size > 0, size.isMultiple(of: 2) else { throw Failure.unsupportedWAV }
                        payload = start..<end
                    default: break
                    }
                    offset = end + (size & 1)
                }
                guard offset == bytes.count, let rate, let payload,
                      payload.count / 2 <= Int(rate.rawValue) * 60 else { throw Failure.unsupportedWAV }
                let samples = stride(from: payload.lowerBound, to: payload.upperBound, by: 2)
                    .map { Int16(bitPattern: uint16($0)) }
                return (rate, samples)
            }
            (rate, samples) = parsed
        }

        static func encode(samples: [Int16], rate: DSHVoiceEchoCanceller.SampleRate) -> Data {
            let dataSize = UInt32(samples.count * MemoryLayout<Int16>.size)
            var output = Data()
            output.reserveCapacity(44 + Int(dataSize))
            func append<T: FixedWidthInteger>(_ value: T) {
                var little = value.littleEndian
                withUnsafeBytes(of: &little) { output.append(contentsOf: $0) }
            }
            output.append(contentsOf: "RIFF".utf8)
            append(dataSize + 36)
            output.append(contentsOf: "WAVEfmt ".utf8)
            append(UInt32(16))
            append(UInt16(1))
            append(UInt16(1))
            append(UInt32(rate.rawValue))
            append(UInt32(rate.rawValue) * 2)
            append(UInt16(2))
            append(UInt16(16))
            output.append(contentsOf: "data".utf8)
            append(dataSize)
            let littleEndianSamples = samples.map(\.littleEndian)
            littleEndianSamples.withUnsafeBytes { output.append(contentsOf: $0) }
            return output
        }
    }
}
