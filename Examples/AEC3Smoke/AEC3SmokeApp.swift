import AVFAudio
import DSHAEC3
import SwiftUI

@main
struct AEC3SmokeApp: App {
    @State private var status = "Checking echo cancellation"

    var body: some Scene {
        WindowGroup {
            Text(status).task {
                let report = await Task.detached { EchoFixture.run() }.value
                status = report.passed ? "Echo cancellation verified" : "Echo cancellation check failed"
                guard let value = ProcessInfo.processInfo.environment["DSH_AEC3_RUN_ID"],
                      let id = UUID(uuidString: value) else { return }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let destination = URL.documentsDirectory.appendingPathComponent("aec3-\(id.uuidString).json")
                try? encoder.encode(report).write(to: destination, options: .atomic)
            }
        }
    }
}

private enum EchoFixture {
    struct Measurement: Codable {
        let sampleRate: Int32
        let inputRMS: Double
        let outputRMS: Double
        let reductionDB: Double
        let nearEndRelativeRMS: Double
    }

    struct Report: Codable {
        let passed: Bool
        let measurements: [Measurement]
        let invalidArgumentsRejected: Bool
        let error: String?
        var live: LiveMeasurement? = nil
    }

    struct LiveMeasurement: Codable {
        let pairedFrames: Int
        let reductionDB: Double
        let overflowDetected: Bool
        let missingRenderDiscarded: Bool
    }

    struct CheckError: Error { let description: String }

    static func run() -> Report {
        var measurements: [Measurement] = []
        do {
            try checkArguments()
            measurements.append(try measure(.hz16000))
            measurements.append(try measure(.hz32000))
            measurements.append(try measure(.hz48000))
            var report = Report(passed: true, measurements: measurements, invalidArgumentsRejected: true, error: nil)
            if #available(iOS 18.0, *) { report.live = try measureLivePipeline() }
            return report
        } catch {
            return Report(passed: false, measurements: measurements, invalidArgumentsRejected: false, error: String(describing: error))
        }
    }

    @available(iOS 18.0, *)
    private static func measureLivePipeline() throws -> LiveMeasurement {
        let sampleRate = 48_000
        let frameSamples = 480
        let frameCount = 450
        let echo = try DSHLiveEchoPCM(rate: .hz48000, delayMilliseconds: 40)
        echo.setPlayback(true)
        let render = synthesizeRender(samples: frameSamples * frameCount)
        let delay = frameSamples * 4
        let capture = render.indices.map { index -> Int16 in
            guard index >= delay + frameSamples / 5 else { return 0 }
            return Int16(Double(render[index - delay]) * 0.66 + Double(render[index - delay - frameSamples / 5]) * 0.18)
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameSamples)) else {
            throw CheckError(description: "Synthetic audio buffer could not be created")
        }
        func append(_ data: [Int16], _ range: Range<Int>, to queue: DSHLivePCMQueue) {
            buffer.frameLength = AVAudioFrameCount(range.count)
            if let pcm = buffer.floatChannelData?[0] {
                for (index, sample) in range.enumerated() { pcm[index] = Float(data[sample]) / 32_768 }
            }
            let seconds = 50 + Double(range.lowerBound) / Double(sampleRate)
            queue.append(buffer, at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: seconds)), rate: sampleRate)
        }
        var output: [Int16] = []
        for frame in 0..<frameCount {
            let start = frame * frameSamples
            append(render, start..<start + 176, to: echo.render)
            append(render, start + 176..<start + frameSamples, to: echo.render)
            append(capture, start..<start + 303, to: echo.capture)
            append(capture, start + 303..<start + frameSamples, to: echo.capture)
            try echo.drain { output.append(contentsOf: $0) }
        }
        try echo.drain(holdBack: 0) { output.append(contentsOf: $0) }
        guard echo.matchedFrames == frameCount, output.count == capture.count else {
            throw CheckError(description: "Audio callback fragments did not pair on the shared clock")
        }
        let measured = frameSamples * 200..<capture.count
        let reduction = 10 * log10(power(Array(capture[measured])) / max(power(Array(output[measured])), 1))
        guard reduction >= 9 else { throw CheckError(description: "Live worker reduced only \(reduction) dB") }

        let ring = DSHLivePCMQueue(frameSamples: frameSamples, capacity: 2)
        ring.append(count: frameSamples * 3, clock: 0) { _ in 1 }
        guard ring.hasGap && ring.available == 2 else { throw CheckError(description: "Audio ring did not report overflow") }

        for playbackEnded in [false, true] {
            let missing = try DSHLiveEchoPCM(rate: .hz48000, delayMilliseconds: 40)
            missing.setPlayback(true)
            missing.capture.append(count: frameSamples * 8, clock: 0) { _ in 1 }
            if playbackEnded { missing.setPlayback(false) }
            do {
                try missing.drain(holdBack: 0) { _ in throw CheckError(description: "Unpaired playback audio escaped the worker") }
                throw CheckError(description: "A missing reference failed to stop the worker")
            } catch DSHLiveEchoPCM.Failure.audioGap {}
        }
        return LiveMeasurement(pairedFrames: echo.matchedFrames, reductionDB: reduction, overflowDetected: true, missingRenderDiscarded: true)
    }

    private static func checkArguments() throws {
        if let unsupported = dsh_aec3_create(44_100) {
            dsh_aec3_destroy(unsupported)
            throw CheckError(description: "Unsupported sample rate accepted")
        }
        let filter = try DSHVoiceEchoCanceller(sampleRate: .hz16000)
        let frame = [Int16](repeating: 0, count: filter.samplesPerFrame)
        do {
            _ = try filter.process(render: [], capture: frame, delayMilliseconds: 0)
            throw CheckError(description: "Invalid frame accepted")
        } catch DSHVoiceEchoCanceller.Failure.invalidFrame {}
        do {
            _ = try filter.process(render: frame, capture: frame, delayMilliseconds: 501)
            throw CheckError(description: "Invalid delay accepted")
        } catch DSHVoiceEchoCanceller.Failure.invalidDelay {}
    }

    private static func measure(_ sampleRate: DSHVoiceEchoCanceller.SampleRate) throws -> Measurement {
        let filter = try DSHVoiceEchoCanceller(sampleRate: sampleRate)
        let frameSize = filter.samplesPerFrame
        let frameCount = 450
        let render = synthesizeRender(samples: frameSize * frameCount)
        let delay = frameSize * 4
        var inputPower = 0.0
        var outputPower = 0.0
        var measuredSamples = 0
        for frame in 0..<frameCount {
            let first = frame * frameSize
            let samples = first..<first + frameSize
            let capture = samples.map { index -> Int16 in
                guard index >= delay + frameSize / 5 else { return 0 }
                let firstEcho = Double(render[index - delay]) * 0.66
                let secondEcho = Double(render[index - delay - frameSize / 5]) * 0.18
                return Int16(firstEcho + secondEcho)
            }
            let output = try filter.process(render: Array(render[samples]), capture: capture, delayMilliseconds: 40)
            if frame >= 200 {
                inputPower += power(capture)
                outputPower += power(output)
                measuredSamples += output.count
            }
        }
        let inputRMS = sqrt(inputPower / Double(measuredSamples))
        let outputRMS = sqrt(outputPower / Double(measuredSamples))
        let reduction = 20 * log10(inputRMS / max(outputRMS, 0.001))
        guard inputRMS > 100, reduction >= 9 else {
            throw CheckError(description: "Echo reduced only \(reduction) dB at \(sampleRate.rawValue) Hz")
        }

        try filter.reset()
        let zero = [Int16](repeating: 0, count: frameSize)
        let local = (0..<frameSize).map { index in
            Int16(sin(2 * Double.pi * 5 * Double(index) / Double(frameSize)) * 9_000)
        }
        var localPower = 0.0
        for frame in 0..<48 {
            let output = try filter.process(render: zero, capture: local, delayMilliseconds: 0)
            if frame >= 24 { localPower += power(output) }
        }
        let relativeRMS = sqrt(localPower / (power(local) * 24))
        guard (0.6...1.2).contains(relativeRMS) else {
            throw CheckError(description: "Near-end signal RMS ratio \(relativeRMS) after reset")
        }
        return Measurement(sampleRate: sampleRate.rawValue, inputRMS: inputRMS, outputRMS: outputRMS,
                           reductionDB: reduction, nearEndRelativeRMS: relativeRMS)
    }

    private static func synthesizeRender(samples: Int) -> [Int16] {
        var state: UInt32 = 0x3b84_e912
        var lowPass = 0.0
        return (0..<samples).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            let noise = Double(Int16(truncatingIfNeeded: state >> 16)) / 32_768
            lowPass = 0.58 * lowPass + 0.42 * noise
            return Int16(lowPass * 13_500)
        }
    }

    private static func power(_ samples: [Int16]) -> Double {
        samples.reduce(0.0) { sum, sample in sum + Double(sample) * Double(sample) }
    }
}
