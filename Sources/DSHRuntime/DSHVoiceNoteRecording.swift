#if os(iOS) || os(macOS)
import AVFoundation
import Foundation

/// The native recorder's bounded PCM CAF. Only the normalized WAV leaves its private temporary directory.
enum DSHVoiceNoteRecording {
    static let sampleRate = 16_000
    static let maximumSeconds = 25
    static let maximumFileBytes = 1_048_576

    static var settings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    static func draft(from file: URL) throws -> DSHVoiceNoteStore.Draft {
        try Task.checkCancellation()
        let metadata = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard metadata.isRegularFile == true, metadata.isSymbolicLink == false, let bytes = metadata.fileSize,
              (1...maximumFileBytes).contains(bytes) else { throw DSHVoiceNoteError.unsupportedWAV }
        let reader = try AVAudioFile(forReading: file, commonFormat: .pcmFormatInt16, interleaved: true)
        let format = reader.processingFormat
        guard reader.fileFormat.commonFormat == .pcmFormatInt16, format.sampleRate == Double(sampleRate),
              format.channelCount == 1, reader.length > 0 else { throw DSHVoiceNoteError.unsupportedWAV }
        let count = AVAudioFrameCount(min(reader.length, AVAudioFramePosition(sampleRate * maximumSeconds)))
        let capacity = min(count, 4096)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw DSHVoiceNoteError.unsupportedWAV }
        var pcm = Data(capacity: Int(count) * MemoryLayout<Int16>.size)
        var remaining = count
        while remaining > 0 {
            try Task.checkCancellation()
            try reader.read(into: buffer, frameCount: min(remaining, capacity))
            guard buffer.frameLength > 0, buffer.frameLength <= remaining,
                  let samples = buffer.int16ChannelData?[0] else { throw DSHVoiceNoteError.unsupportedWAV }
            let bytes = UnsafeRawPointer(samples).assumingMemoryBound(to: UInt8.self)
            pcm.append(bytes, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
            remaining -= buffer.frameLength
        }
        try Task.checkCancellation()
        return try DSHVoiceNoteStore.recordingDraft(pcm: pcm, sampleRate: sampleRate)
    }
}
#endif
