#if canImport(DSHAEC3)
import AVFAudio
import DSHRuntime
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct VerificationEchoView: View {
    private enum Selection { case reference, recording, export }
    private struct AudioFile {
        let name: String
        let path: String
    }

    @Environment(\.dismiss) private var dismiss
    @State private var reference: AudioFile?
    @State private var recording: AudioFile?
    @State private var output: String?
    @State private var delay = 40
    @State private var selection = Selection.reference
    @State private var selecting = false
    @State private var processing: Task<Void, Never>?
    @State private var status: String?
    @State private var player: AVAudioPlayer?
    let workspace: DSHWorkspace

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        open(.reference)
                    } label: {
                        Label(reference?.name ?? "选取参考音频", systemImage: "speaker.wave.2")
                            .lineLimit(1)
                    }
                    Button {
                        open(.recording)
                    } label: {
                        Label(recording?.name ?? "选取采集音频", systemImage: "waveform")
                            .lineLimit(1)
                    }
                    Stepper("参考延迟 \(delay) 毫秒", value: $delay, in: 0...500, step: 10)
                } footer: {
                    Text("选取两段时长和采样率一致的单声道 16 位 PCM WAV。")
                }
                .disabled(processing != nil)

                if processing != nil {
                    Button("取消处理", systemImage: "stop.circle", role: .destructive) { processing?.cancel() }
                } else {
                    Button("消除回声", systemImage: "waveform.badge.minus", action: process)
                        .disabled(reference == nil || recording == nil)
                }

                if let output {
                    Section("结果") {
                        Text(output).font(.footnote).textSelection(.enabled)
                        Button("播放", systemImage: "play.circle") {
                            Task { await play(output) }
                        }
                        Button("存到文件", systemImage: "square.and.arrow.up") { open(.export) }
                    }
                }
                if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
            }
            .navigationTitle("回声消除")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
            .fileImporter(isPresented: $selecting,
                          allowedContentTypes: selection == .export ? [.folder] : [.wav]) { result in
                let action = selection
                Task { await receive(result, selection: action) }
            }
        }
        .onDisappear {
            processing?.cancel()
            player?.stop()
        }
    }

    private func open(_ action: Selection) {
        selection = action
        selecting = true
    }

    private func receive(_ result: Result<URL, Error>, selection: Selection) async {
        do {
            let url = try result.get()
            if selection == .export {
                guard let output else { return }
                _ = try await workspace.exportFile(output, to: url)
                status = "已存到文件"
                return
            }
            try await workspace.createDirectory("echo-inputs")
            let path = try await workspace.importFile(from: url, to: "echo-inputs/\(UUID().uuidString.lowercased()).wav",
                                                      maxBytes: DSHWorkspaceEchoFilter.inputLimit)
            let file = AudioFile(name: url.lastPathComponent, path: path)
            if selection == .reference { reference = file } else { recording = file }
            output = nil
            status = nil
        } catch {
            status = error.localizedDescription
        }
    }

    private func process() {
        guard processing == nil, let reference, let recording else { return }
        player?.stop()
        status = nil
        output = nil
        let requestedDelay = delay
        processing = Task {
            defer { processing = nil }
            do {
                output = try await DSHWorkspaceEchoFilter(workspace: workspace)
                    .filter(renderPath: reference.path, capturePath: recording.path, delayMilliseconds: requestedDelay)
            } catch is CancellationError {
                status = "已取消"
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func play(_ path: String) async {
        do {
            let bytes = try await workspace.read(path, maxBytes: DSHWorkspaceEchoFilter.inputLimit)
            let next = try AVAudioPlayer(data: bytes)
            player?.stop()
            player = next
            if !next.play() { status = "无法播放结果" }
        } catch {
            status = error.localizedDescription
        }
    }
}
#endif
