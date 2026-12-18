import AVFoundation
import Foundation
import XCTest
@testable import DSHRuntime

final class DSHVoiceNoteTests: XCTestCase {
    func testProtectedNotesReopenAndStayInTheAssignedScope() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let bot = UUID()
        let session = DSHVoiceNoteStore.Destination.session(bot.uuidString.lowercased())
        let directBot = DSHVoiceNoteStore.Destination.bot(bot)
        let first = try fixture.store(account: "owner")
        let source = Self.wav(rate: 16_000, count: 1_600, includeMetadata: true)
        let note = try await first.save(source, in: session, role: .user,
                                        transcript: "自选本机音频", messageID: "message-1")
        let reopened = try fixture.store(account: "owner")
        let listed = try await reopened.list(in: session)
        XCTAssertEqual(listed, [note])
        XCTAssertEqual(note.duration, 0.1, accuracy: 0.000_001)
        let opened = try await reopened.open(note.id, in: session)
        XCTAssertEqual(opened?.note, note)
        XCTAssertEqual(opened?.wav, Self.wav(rate: 16_000, count: 1_600))
        let playbackData = try XCTUnwrap(opened?.wav)
        let decoder = try AVAudioPlayer(data: playbackData, fileTypeHint: AVFileType.wav.rawValue)
        XCTAssertEqual(decoder.duration, note.duration, accuracy: 0.001)

        let otherAccount = try fixture.store(account: "other")
        let otherWorkspace = try fixture.store(account: "owner", workspace: fixture.otherWorkspace)
        let otherNotes = try await otherAccount.list(in: session)
        let otherClip = try await otherWorkspace.open(note.id, in: session)
        let botClip = try await reopened.open(note.id, in: directBot)
        let crossScopeDelete = try await otherAccount.remove(note.id, in: session)
        XCTAssertTrue(otherNotes.isEmpty)
        XCTAssertNil(otherClip)
        XCTAssertNil(botClip)
        XCTAssertFalse(crossScopeDelete)

        let botNote = try await first.save(Self.wav(rate: 48_000, count: 2_400), in: directBot, role: .assistant)
        let listedBot = try await reopened.list(in: directBot)
        XCTAssertEqual(listedBot.map(\.id), [botNote.id])
        let noteFile = try fixture.diskFile(note.id)
        let permissions = try FileManager.default.attributesOfItem(atPath: noteFile.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(permissions?.intValue, 0o600)
        let workspaceFiles = try await fixture.workspace.list()
        XCTAssertTrue(workspaceFiles.isEmpty)

        let removed = try await first.remove(note.id, in: session)
        let removedAgain = try await reopened.remove(note.id, in: session)
        let deleted = try await reopened.open(note.id, in: session)
        let unaffected = try await reopened.list(in: directBot)
        XCTAssertTrue(removed)
        XCTAssertFalse(removedAgain)
        XCTAssertNil(deleted)
        XCTAssertEqual(unaffected, [botNote])
    }

    func testFilesImportAndMalformedAudioLeaveNoPartialRecord() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let store = try fixture.store(account: "owner")
        let destination = DSHVoiceNoteStore.Destination.session("conversation")
        let source = fixture.root.appendingPathComponent("picked.wav")
        let wave = Self.wav(rate: 32_000, count: 80)
        try wave.write(to: source)
        let selected = try await store.importWAV(from: source, in: destination, role: .user)
        try FileManager.default.removeItem(at: source)
        let imported = try await store.open(selected.id, in: destination)
        XCTAssertEqual(imported?.wav, wave)

        var truncated = wave
        truncated.removeLast()
        var forgedLength = wave
        forgedLength.replaceSubrange(40..<44, with: [255, 255, 255, 255])
        for invalid in [Data("RIFF".utf8), truncated, forgedLength, Self.wav(rate: 44_100, count: 80),
                        Self.wav(rate: 16_000, count: 80, channels: 2), Self.wav(rate: 16_000, count: 0)] {
            do {
                _ = try await store.save(invalid, in: destination, role: .assistant)
                XCTFail("Invalid WAV accepted")
            } catch let error as DSHVoiceNoteError { XCTAssertEqual(error, .unsupportedWAV) }
        }
        do {
            _ = try await store.save(Self.wav(rate: 16_000, count: 480_001), in: destination, role: .user)
            XCTFail("Overlong note accepted")
        } catch let error as DSHVoiceNoteError { XCTAssertEqual(error, .recordingTooLong) }
        do {
            _ = try await store.save(wave, in: destination, role: .user, transcript: String(repeating: "甲", count: 1500))
            XCTFail("Oversized UTF-8 transcript accepted")
        } catch let error as DSHVoiceNoteError { XCTAssertEqual(error, .invalidMetadata) }
        let list = try await store.list(in: destination)
        XCTAssertEqual(list, [selected])
    }

    func testCorruptedRecordAndSymlinkAreNotOpened() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let store = try fixture.store(account: "owner")
        let destination = DSHVoiceNoteStore.Destination.session("conversation")
        let audio = Self.wav(rate: 16_000, count: 200)
        let corrupted = try await store.save(audio, in: destination, role: .user)
        let linked = try await store.save(audio, in: destination, role: .user)
        let healthy = try await store.save(audio, in: destination, role: .assistant)
        let corruptedPath = try fixture.diskFile(corrupted.id)
        let handle = try FileHandle(forWritingTo: corruptedPath)
        try handle.truncate(atOffset: 20)
        try handle.close()
        let linkedPath = try fixture.diskFile(linked.id)
        try FileManager.default.removeItem(at: linkedPath)
        try FileManager.default.createSymbolicLink(at: linkedPath, withDestinationURL: fixture.diskFile(healthy.id))

        for invalid in [corrupted.id, linked.id] {
            do {
                _ = try await store.open(invalid, in: destination)
                XCTFail("Untrusted record accepted")
            } catch let error as DSHVoiceNoteError { XCTAssertEqual(error, .corruptedNote) }
        }
        let available = try await store.list(in: destination)
        XCTAssertEqual(available, [healthy])
        let removedLink = try await store.remove(linked.id, in: destination)
        let unaffected = try await store.open(healthy.id, in: destination)
        XCTAssertTrue(removedLink)
        XCTAssertNotNil(unaffected)
    }

    func testSeparateStoreHandlesPublishAndReadSameDestination() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let store = try fixture.store(account: "owner")
        let second = try fixture.store(account: "owner")
        let destination = DSHVoiceNoteStore.Destination.bot(UUID())
        let audio = Self.wav(rate: 24_000, count: 230)
        async let first = store.save(audio, in: destination, role: .assistant)
        async let last = second.save(audio, in: destination, role: .user)
        let ids = try await Set([first.id, last.id])
        let notes = try await second.list(in: destination)
        XCTAssertEqual(notes.count, 2)
        XCTAssertEqual(Set(notes.map(\.id)), ids)
        for note in notes {
            let reopened = try await store.open(note.id, in: destination)
            XCTAssertEqual(reopened?.wav, audio)
        }
    }

    func testMicrophoneCAFStaysInMemoryUntilExplicitSaveAndCanBeDecoded() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let store = try fixture.store(account: "owner")
        let destination = DSHVoiceNoteStore.Destination.session("recording-session")
        let file = fixture.root.appendingPathComponent("capture.caf")
        try Self.writeCapture(file, rate: 16_000, count: 401_600)

        let draft = try DSHVoiceNoteRecording.draft(from: file)
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(draft.sampleCount, 400_000)
        let audio = try AVAudioPlayer(data: draft.wav, fileTypeHint: AVFileType.wav.rawValue)
        XCTAssertEqual(audio.duration, 25, accuracy: 0.001)
        let beforeSave = try await store.list(in: destination)
        XCTAssertTrue(beforeSave.isEmpty)

        let saved = try await store.save(draft, in: destination)
        let reopened = try await store.open(saved.id, in: destination)
        XCTAssertEqual(reopened?.wav, draft.wav)
        XCTAssertNil(saved.transcript)
        XCTAssertNil(saved.messageID)
    }

    func testMicrophoneConversionRejectsWrongFormatAndCancellation() async throws {
        let fixture = try Fixture()
        defer { fixture.clean() }
        let wrongRate = fixture.root.appendingPathComponent("wrong-rate.caf")
        try Self.writeCapture(wrongRate, rate: 24_000, count: 320)
        XCTAssertThrowsError(try DSHVoiceNoteRecording.draft(from: wrongRate))

        let recorded = fixture.root.appendingPathComponent("picked.caf")
        try Self.writeCapture(recorded, rate: 16_000, count: 320)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try DSHVoiceNoteRecording.draft(from: recorded)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Cancelled microphone conversion returned a draft")
        } catch is CancellationError {}
    }

    private static func writeCapture(_ url: URL, rate: Double, count: AVAudioFrameCount) throws {
        var settings = DSHVoiceNoteRecording.settings
        settings[AVSampleRateKey] = rate
        let writer = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: count))
        buffer.frameLength = count
        let samples = try XCTUnwrap(buffer.int16ChannelData?[0])
        for frame in 0..<Int(count) { samples[frame] = Int16(frame % 17_000) }
        try writer.write(from: buffer)
    }

    private struct Fixture {
        let root: URL
        let workspace: DSHWorkspace
        let otherWorkspace: DSHWorkspace

        init() throws {
            let id = UUID().uuidString
            root = URL.temporaryDirectory.appendingPathComponent("dsh-voice-note-test-" + id, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            workspace = try DSHWorkspace(id: ".voice-note-test-" + id)
            otherWorkspace = try DSHWorkspace(id: ".voice-note-test-other-" + id)
        }

        func store(account: String, workspace: DSHWorkspace? = nil) throws -> DSHVoiceNoteStore {
            try DSHVoiceNoteStore(workspace: workspace ?? self.workspace, accountID: account, privateDirectory: root)
        }

        func diskFile(_ id: UUID) throws -> URL {
            let name = id.uuidString.lowercased() + ".note"
            let items = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
            while let url = items?.nextObject() as? URL, url.isFileURL {
                if url.lastPathComponent == name { return url }
            }
            throw CocoaError(.fileNoSuchFile)
        }

        func clean() {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: workspace.rootURL)
            try? FileManager.default.removeItem(at: otherWorkspace.rootURL)
        }
    }

    private static func wav(rate: UInt32, count: Int, includeMetadata: Bool = false, channels: UInt16 = 1) -> Data {
        let dataSize = UInt32(count) * UInt32(channels) * 2
        var wave = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var value = value.littleEndian
            Swift.withUnsafeBytes(of: &value) { wave.append(contentsOf: $0) }
        }
        append(dataSize + 36 + (includeMetadata ? 14 : 0))
        wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(channels)
        append(rate)
        append(rate * UInt32(channels) * 2)
        append(channels * 2)
        append(UInt16(16))
        if includeMetadata { wave.append(contentsOf: [76, 73, 83, 84, 5, 0, 0, 0, 120, 120, 120, 120, 120, 0]) }
        wave.append(contentsOf: "data".utf8)
        append(dataSize)
        wave.append(Data(repeating: 12, count: Int(dataSize)))
        return wave
    }
}
