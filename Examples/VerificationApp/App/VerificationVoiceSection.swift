import DSHRuntime
import SwiftUI

@MainActor
struct VerificationVoiceSection: View {
    let canSend: Bool
    let latestReply: String?
    let workspace: DSHWorkspace?
    let sessionID: String
    let onSend: (String) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var microphone = NativeVoiceCapture()
    @State private var speaker = NativeSpeechPlayer()
    @State private var recordingTask: Task<Void, Never>?
    @State private var playbackTask: Task<Void, Never>?
    @State private var phase: NativeVoiceCapture.Phase?
    @State private var localeID = "auto"
    @State private var draft = ""
    @State private var status: String?
    @State private var liveActive = false
    @State private var showsNotes = false

    private static let transmissionLimit = 16 * 1024
    private static var playbackOwner: UUID?
    private static var liveOwner: UUID?

    private struct NotesContext: Hashable {
        let workspace: URL
        let sessionID: String
    }

    private var notesContext: NotesContext? { workspace.map { .init(workspace: $0.rootURL, sessionID: sessionID) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            controls
            #if canImport(DSHAEC3)
            if #available(iOS 18.0, *) {
                VerificationLiveVoiceControls(
                    latestReply: reply, locale: locale, isActive: $liveActive,
                    canStart: recordingTask == nil && playbackTask == nil,
                    reserve: Self.reserveLiveAudio, release: Self.releaseLiveAudio,
                    receive: receiveTranscript
                )
            }
            #endif
            if let phase { phaseLabel(phase) }
            TextField("转写内容", text: $draft, axis: .vertical)
                .lineLimit(2...6)
                .disabled(recordingTask != nil || liveActive)
                .accessibilityHint("可在发送前修改文字")
            if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
        }
        .onDisappear(perform: stopAudio)
        .sheet(isPresented: $showsNotes) {
            if let workspace {
                VerificationVoiceNotes(workspace: workspace, sessionID: sessionID,
                                       reserveAudio: Self.reserveLiveAudio, releaseAudio: Self.releaseLiveAudio)
                    .id(notesContext)
            }
        }
        .onChange(of: notesContext) { _, _ in showsNotes = false }
        .onChange(of: scenePhase) { _, next in
            if next == .background || (next == .inactive && phase == .recording) { stopAudio() }
        }
    }

    private var controls: some View {
        HStack(spacing: 4) {
            if phase == .recording {
                iconButton("停止并转写", "stop.circle.fill", action: microphone.stopRecording)
                    .foregroundStyle(.red)
            } else if recordingTask != nil {
                iconButton("取消本次语音", "xmark.circle") { recordingTask?.cancel() }
            } else {
                iconButton("开始录音", "mic.circle", action: record)
                    .disabled(playbackTask != nil || liveActive)
            }
            Menu {
                Picker("转写语言", selection: $localeID) {
                    Text("跟随系统").tag("auto")
                    Text("普通话").tag("zh-CN")
                    Text("粤语").tag("yue-Hant-HK")
                    Text("英语（美国）").tag("en-US")
                }
            } label: {
                Image(systemName: "globe").frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel("转写语言")
            .disabled(recordingTask != nil || liveActive)
            if playbackTask != nil {
                iconButton("停止朗读", "stop.circle") { speaker.stop(); playbackTask?.cancel() }
            } else {
                iconButton("朗读最新回复", "speaker.wave.2", action: readReply)
                    .disabled(recordingTask != nil || liveActive || reply.isEmpty)
            }
            Spacer(minLength: 0)
            if workspace != nil {
                iconButton("会话语音附件", "waveform") { showsNotes = true }
                    .disabled(recordingTask != nil || playbackTask != nil || liveActive)
            }
            iconButton("发送转写文字", "arrow.up.circle.fill", action: sendDraft)
                .disabled(recordingTask != nil || liveActive || !canSend || text.isEmpty || text.utf8.count > Self.transmissionLimit)
        }
        .buttonStyle(.borderless)
    }

    private var text: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var reply: String { latestReply?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    private var locale: Locale { localeID == "auto" ? .current : Locale(identifier: localeID) }

    private func iconButton(_ label: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).imageScale(.large).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(label)
    }

    @ViewBuilder
    private func phaseLabel(_ phase: NativeVoiceCapture.Phase) -> some View {
        switch phase {
        case .authorizing: Label("检查语音权限", systemImage: "lock.shield").font(.footnote)
        case .recording: Label("正在录音 · 最长 25 秒", systemImage: "record.circle").font(.footnote).foregroundStyle(.red)
        case .transcribing: ProgressView("正在本机转写").font(.footnote)
        }
    }

    private func record() {
        guard recordingTask == nil, playbackTask == nil, scenePhase == .active else { return }
        guard Self.playbackOwner == nil, Self.liveOwner == nil, !NativeVoiceCapture.isActive else { status = "另一个窗口正在使用语音"; return }
        let locale = self.locale
        status = nil
        recordingTask = Task {
            defer { phase = nil; recordingTask = nil }
            guard Self.playbackOwner == nil, Self.liveOwner == nil else { status = "另一个窗口正在使用语音"; return }
            do {
                let result = try await microphone.record(locale: locale) { phase = $0 }
                try Task.checkCancellation()
                receiveTranscript(result)
            } catch is CancellationError {
                status = "本次语音已取消"
            } catch {
                status = Self.captureMessage(error)
            }
        }
    }

    private func sendDraft() {
        let selected = text
        guard canSend, recordingTask == nil, !liveActive, !selected.isEmpty, selected.utf8.count <= Self.transmissionLimit else { return }
        onSend(selected)
        draft = ""
        status = nil
    }

    private func readReply() {
        let selected = String(reply.prefix(4_000))
        guard recordingTask == nil, playbackTask == nil, scenePhase == .active, !selected.isEmpty else { return }
        guard Self.playbackOwner == nil, Self.liveOwner == nil, !NativeVoiceCapture.isActive else { status = "另一个窗口正在使用语音"; return }
        status = reply.count > selected.count ? "朗读回复的前 4,000 字" : nil
        let owner = UUID()
        Self.playbackOwner = owner
        playbackTask = Task {
            defer {
                playbackTask = nil
                if Self.playbackOwner == owner { Self.playbackOwner = nil }
            }
            do { try await speaker.speak(selected) }
            catch is CancellationError {}
            catch { status = "系统语音暂不可用" }
        }
    }

    private func stopAudio() {
        recordingTask?.cancel()
        playbackTask?.cancel()
        speaker.stop()
    }

    private func receiveTranscript(_ result: String) {
        let recognized = result.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recognized.isEmpty else { status = "未识别到语音"; return }
        draft = recognized
        status = recognized.utf8.count > Self.transmissionLimit ? "请缩短转写内容后发送" : nil
    }

    private static func reserveLiveAudio(_ id: UUID) -> Bool {
        guard liveOwner == nil, playbackOwner == nil, !NativeVoiceCapture.isActive else { return false }
        liveOwner = id
        return true
    }

    private static func releaseLiveAudio(_ id: UUID) {
        if liveOwner == id { liveOwner = nil }
    }

    static func captureMessage(_ error: Error, fallback: String = "无法完成本次转写") -> String {
        if case NativeCapabilityError.unavailable(.speechTranscription, let availability) = error {
            switch availability {
            case .denied, .restricted: return "请在系统设置中检查语音识别权限"
            case .unsupported: return "当前设备或所选语言不支持本机转写"
            case .missingUsageDescription: return "当前构建未启用语音识别"
            default: return "本机语音识别暂不可用"
            }
        }
        switch error as? NativeVoiceCaptureError {
        case .busy: return "另一个窗口正在使用语音"
        case .microphoneDenied: return "请在系统设置中检查麦克风权限"
        case .missingMicrophoneUsageDescription: return "当前构建未启用麦克风"
        case .microphoneUnavailable: return "没有可用的麦克风"
        case .requiresForeground: return "请解锁设备并在 App 前台重试"
        case .interrupted: return "本次录音已中断"
        case .timedOut: return "录音超时，请重试"
        default: return fallback
        }
    }
}

#if canImport(DSHAEC3)
@available(iOS 18.0, *)
@MainActor
private struct VerificationLiveVoiceControls: View {
    let latestReply: String
    let locale: Locale
    @Binding var isActive: Bool
    let canStart: Bool
    let reserve: (UUID) -> Bool
    let release: (UUID) -> Void
    let receive: (String) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var session = DSHLiveVoiceSession()
    @State private var listening: Task<Void, Never>?
    @State private var speaking: Task<Void, Never>?
    @State private var phase: DSHLiveVoiceSession.Phase?
    @State private var message: String?

    var body: some View {
        HStack(spacing: 4) {
            if phase == .listening {
                icon("结束实时录音并转写", "stop.circle.fill") { session.stopListening() }
                    .foregroundStyle(.red)
                if speaking != nil {
                    icon("停止实时语音朗读", "speaker.slash") { session.stopPlayback(); speaking?.cancel() }
                } else {
                    icon("在实时语音中朗读回复片段", "speaker.wave.2", action: speak)
                        .disabled(latestReply.isEmpty)
                }
                Label("正在实时采音", systemImage: "waveform").font(.caption).foregroundStyle(.red)
            } else if isActive {
                icon("取消实时语音", "xmark.circle", action: cancel)
                Text(phase == .finishing ? "正在本机转写" : "检查实时语音权限").font(.caption)
            } else {
                icon("开始实时语音", "waveform.badge.mic", action: start)
                    .disabled(!canStart)
                Text("实时语音").font(.caption).foregroundStyle(.secondary)
            }
            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .buttonStyle(.borderless)
        .onDisappear(perform: cancel)
        .onChange(of: scenePhase) { _, next in
            if next == .background || (next == .inactive && phase == .listening) { cancel() }
        }
    }

    private func icon(_ label: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).imageScale(.large).frame(minWidth: 44, minHeight: 44) }
            .accessibilityLabel(label)
    }

    private func start() {
        guard canStart, !isActive, scenePhase == .active else { return }
        let id = UUID()
        guard reserve(id) else { message = "另一个窗口正在使用语音"; return }
        isActive = true
        message = nil
        listening = Task {
            defer {
                release(id)
                isActive = false
                phase = nil
                listening = nil
                speaking?.cancel()
            }
            do {
                let transcript = try await session.listen(locale: locale) { phase = $0 }
                try Task.checkCancellation()
                receive(transcript)
            } catch is CancellationError {} catch {
                message = VerificationVoiceSection.captureMessage(error)
                if error is DSHLiveVoiceSession.Failure || error is DSHLiveEchoPCM.Failure {
                    message = "实时音频不可用或已中断"
                }
            }
        }
    }

    private func speak() {
        guard phase == .listening, speaking == nil, !latestReply.isEmpty else { return }
        message = nil
        let excerpt = String(latestReply.prefix(120))
        speaking = Task {
            defer { speaking = nil }
            do { try await session.speak(excerpt) }
            catch is CancellationError {}
            catch { message = "回复片段暂不可朗读" }
        }
    }

    private func cancel() {
        listening?.cancel()
        speaking?.cancel()
        session.stopPlayback()
    }
}
#endif
