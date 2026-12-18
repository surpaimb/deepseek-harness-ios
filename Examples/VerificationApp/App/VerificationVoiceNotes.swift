import DSHRuntime
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct VerificationVoiceNotes: View {
    let workspace: DSHWorkspace
    let sessionID: String
    let reserveAudio: (UUID) -> Bool
    let releaseAudio: (UUID) -> Void

    private enum Playing: Equatable { case draft, note(UUID) }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: DSHVoiceNoteStore?
    @State private var notes: [DSHVoiceNoteStore.Note] = []
    @State private var recorder = NativeVoiceCapture()
    @State private var recordingPhase: NativeVoiceCapture.NotePhase?
    @State private var draft: DSHVoiceNoteStore.Draft?
    @State private var player = DSHVoiceNotePlayer()
    @State private var work: Task<Void, Never>?
    @State private var playing: Playing?
    @State private var toDelete: DSHVoiceNoteStore.Note?
    @State private var importing = false
    @State private var feedback: String?

    private var destination: DSHVoiceNoteStore.Destination { .session(sessionID) }

    var body: some View {
        NavigationStack {
            List {
                if let recordingPhase { recordingRow(recordingPhase) }
                if let draft { draftRow(draft) }
                if notes.isEmpty, store != nil, recordingPhase == nil, draft == nil {
                    Text("录制最多 25 秒，或导入最长 30 秒的单声道 PCM WAV。")
                        .foregroundStyle(.secondary)
                }
                ForEach(notes, content: row)
                if let feedback {
                    Label(feedback, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("语音附件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    if recordingPhase == .recording {
                        Button("结束录音", systemImage: "stop.circle.fill", action: recorder.stopRecording)
                            .labelStyle(.iconOnly)
                            .tint(.red)
                            .accessibilityIdentifier("voice-note-stop-recording")
                    } else {
                        Button("录制语音便笺", systemImage: "mic.circle", action: record)
                            .labelStyle(.iconOnly)
                            .disabled(store == nil || work != nil || draft != nil)
                            .accessibilityIdentifier("voice-note-record")
                    }
                    Button("导入 WAV", systemImage: "plus") { importing = true }
                        .labelStyle(.iconOnly)
                        .disabled(store == nil || work != nil || draft != nil)
                }
            }
            .task {
                do {
                    let voiceNotes = try DSHVoiceNoteStore(workspace: workspace, accountID: "verification")
                    notes = try await voiceNotes.list(in: destination)
                    store = voiceNotes
                } catch is CancellationError {} catch { feedback = error.localizedDescription }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.wav], onCompletion: importFile)
            .confirmationDialog("删除这段语音？", isPresented: Binding(
                get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }
            ), titleVisibility: .visible, presenting: toDelete) { note in
                Button("删除", role: .destructive) {
                    start { store in
                        try await store.remove(note.id, in: destination)
                        notes = try await store.list(in: destination)
                    }
                }
            }
            .onDisappear(perform: discardAudioWork)
            .onChange(of: scenePhase) { _, next in
                if next == .background || (next == .inactive && recordingPhase == .recording) { discardAudioWork() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                discardAudioWork()
            }
        }
    }

    private func recordingRow(_ phase: NativeVoiceCapture.NotePhase) -> some View {
        HStack {
            if phase == .recording {
                Label("正在录音 · 最长 25 秒", systemImage: "record.circle").foregroundStyle(.red)
            } else {
                ProgressView(phase == .preparing ? "准备试听" : "检查麦克风权限")
            }
            Spacer()
            noteButton("取消录音", "xmark.circle") { work?.cancel() }
                .accessibilityIdentifier("voice-note-cancel-recording")
        }
        .buttonStyle(.borderless)
    }

    private func draftRow(_ draft: DSHVoiceNoteStore.Draft) -> some View {
        let active = playing == .draft
        return HStack {
            noteButton(active ? "停止试听" : "试听录音", active ? "stop.circle.fill" : "play.circle") {
                if active { player.stop(); work?.cancel() }
                else { play(draft) }
            }
            .disabled(work != nil && !active)
            .accessibilityIdentifier("voice-note-preview")
            VStack(alignment: .leading) {
                Text("录音草稿")
                Text(Duration.seconds(draft.duration), format: .time(pattern: .minuteSecond))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            noteButton("放弃草稿", "trash", role: .destructive) { self.draft = nil }
                .disabled(work != nil)
                .accessibilityIdentifier("voice-note-discard")
            noteButton("保存录音", "checkmark.circle.fill", action: saveDraft)
                .disabled(work != nil)
                .accessibilityIdentifier("voice-note-save")
        }
        .buttonStyle(.borderless)
    }

    private func noteButton(_ label: String, _ symbol: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Image(systemName: symbol).imageScale(.large).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(label)
    }

    private func row(_ note: DSHVoiceNoteStore.Note) -> some View {
        let active = playing == .note(note.id)
        return HStack {
            Button {
                if active { player.stop(); work?.cancel() }
                else { play(note) }
            } label: {
                Image(systemName: active ? "stop.circle.fill" : "play.circle")
                    .imageScale(.large)
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(active ? "停止播放" : "播放语音")
            .disabled(work != nil && !active)
            VStack(alignment: .leading) {
                Text(note.createdAt, format: .dateTime.month().day().hour().minute())
                Text(Duration.seconds(note.duration), format: .time(pattern: .minuteSecond))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(role: .destructive) { toDelete = note } label: {
                Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("删除这段语音")
            .disabled(work != nil)
        }
        .buttonStyle(.borderless)
    }

    private func record() {
        guard draft == nil, scenePhase == .active else { return }
        let owner = UUID()
        start { _ in
            guard reserveAudio(owner) else { throw NativeVoiceCaptureError.busy }
            defer { releaseAudio(owner); recordingPhase = nil }
            let recording = try await recorder.recordVoiceNote { recordingPhase = $0 }
            try Task.checkCancellation()
            guard UIApplication.shared.isProtectedDataAvailable, scenePhase == .active else {
                throw NativeVoiceCaptureError.requiresForeground
            }
            draft = recording
        }
    }

    private func saveDraft() {
        guard let draft, scenePhase == .active, UIApplication.shared.isProtectedDataAvailable else { return }
        start { store in
            _ = try await store.save(draft, in: destination)
            self.draft = nil
            notes = try await store.list(in: destination)
        }
    }

    private func importFile(_ result: Result<URL, any Error>) {
        switch result {
        case .success(let file):
            start { store in
                try await store.importWAV(from: file, in: destination, role: .user)
                notes = try await store.list(in: destination)
            }
        case .failure(let error):
            feedback = error.localizedDescription
        }
    }

    private func play(_ note: DSHVoiceNoteStore.Note) {
        start { store in
            try await play(.note(note.id)) {
                guard let clip = try await store.open(note.id, in: destination) else { throw DSHVoiceNoteError.corruptedNote }
                try await player.play(clip)
            }
        }
    }

    private func play(_ draft: DSHVoiceNoteStore.Draft) {
        start { _ in try await play(.draft) { try await player.play(draft) } }
    }

    private func play(_ selection: Playing, run: @MainActor () async throws -> Void) async throws {
        let owner = UUID()
        guard reserveAudio(owner) else { throw DSHVoiceNotePlayer.Failure.busy }
        playing = selection
        defer { releaseAudio(owner); playing = nil }
        try await run()
    }

    private func discardAudioWork() {
        work?.cancel()
        player.stop()
        draft = nil
    }

    private func start(_ action: @escaping @MainActor (DSHVoiceNoteStore) async throws -> Void) {
        guard work == nil, let store else { return }
        feedback = nil
        work = Task {
            defer { work = nil }
            do { try await action(store) }
            catch is CancellationError {}
            catch let error as NativeVoiceCaptureError { feedback = VerificationVoiceSection.captureMessage(error, fallback: "无法完成本次录音") }
            catch { feedback = error.localizedDescription }
        }
    }
}
