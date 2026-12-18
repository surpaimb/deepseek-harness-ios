# iOS 本机语音便笺

宿主可为 DSH 会话或 Bot 保存用户选定的短录音，并按需播放、查看转写文字或删除。便笺可带已有的 DSH `messageID`，用来在宿主界面关联对应消息。录音和转写记录由宿主独立保存，现有的 DSH 发消息流程继续负责用户确认和模型请求。 [语音便笺存储](../Sources/DSHRuntime/DSHVoiceNoteStore.swift)

默认完整验证 App 在会话语音工具栏提供波形按钮。打开「语音附件」后可录制语音或从 Files 导入 WAV，点按播放或停止，并确认删除。随会话打开时重新读取本机列表。

## 宿主接入

宿主提供当前账号、工作区及会话身份，并在用户从 Files 选择音频或明确保留录音后调用 `importWAV` 或 `save`。普通会话使用 `.session(sessionID)`，Bot 私聊使用 `.bot(bot.id)`。换账号、工作区或会话时，宿主应更新列表并结束上一会话的播放。 [播放接口](../Sources/DSHRuntime/DSHVoiceNotePlayer.swift)

```swift
let store = try DSHVoiceNoteStore(workspace: workspace, accountID: hostAccountID)
let conversation = DSHVoiceNoteStore.Destination.session(sessionID)
let saved = try await store.importWAV(from: selectedURL, in: conversation, role: .user)
let recent = try await store.list(in: conversation)

// 在用户点击播放时调用。
if let clip = try await store.open(saved.id, in: conversation) {
    try await player.play(clip)
}

// 用户确认删除此条便笺后调用。
let removed = try await store.remove(saved.id, in: conversation)
```

每段音频最长 30 秒，文件上限 3 MiB，支持 16、24、32 和 48 kHz 单声道 16 位 PCM WAV。导入时核对 WAV 各区块及采样范围，去掉原文件的附加区块，只保存 PCM 采样和必要的 WAV 头。转写文字由宿主提供，UTF-8 上限 4 KiB。列表默认读取最近 50 条，每次最多 100 条。

便笺保存在应用私有目录，位于智能体工作区之外，并按账号、工作区及会话或 Bot 隔离。音频与便笺资料在同一文件中提交。iOS 文件使用 `completeFileProtection`，待设备解锁后可读写。播放使用系统 `AVAudioPlayer`，可随时停止。切到后台、设备锁屏或系统中断时结束本次播放。 [Apple 文件保护](https://developer.apple.com/documentation/uikit/encrypting-your-app-s-files) · [AVAudioPlayer](https://developer.apple.com/documentation/avfaudio/avaudioplayer)

## 直接录制

在会话的「语音附件」中点麦克风。录音使用用户触发的麦克风授权，最多 25 秒。停止后可试听、放弃或保存草稿。录音先写入受保护的临时 PCM 文件，麦克风停下后转换为内存中的单声道 16 kHz WAV。关闭语音面板、切换会话、App 进入后台或设备锁定时，验证 App 会取消任务并清除草稿。来电或输入设备中断会结束录音。 [录音接口](https://developer.apple.com/documentation/avfaudio/avaudiorecorder/record%28forduration%3A%29) · [设备锁定通知](https://developer.apple.com/documentation/uikit/uiapplication/protecteddatawillbecomeunavailablenotification)

```swift
let draft = try await microphone.recordVoiceNote()

// 用户点击试听。
try await player.play(draft)

// 用户另行点击保存。
let note = try await store.save(draft, in: conversation)
```

`recordVoiceNote` 可报告授权、录音和准备试听三个阶段。调用 `stopRecording()` 完成当前录音，取消所属任务则丢弃。录制语音便笺沿用麦克风用途声明，普通语音转写独立使用 Speech 授权。录制、保存和点播在本机完成。 [音频采集源码](../Sources/DSHRuntime/NativeVoiceCapture.swift)

## 验收

```bash
swift test --filter DSHVoiceNoteTests
```

语音附件的首轮四项存储测试已在 iPhone Air 模拟器通过。新增录制流程后，macOS 六项测试继续覆盖导入、解码、并发保存、重新打开、作用域隔离、删除和无效文件拒绝，并使用与录音相同的 Core Audio PCM 配置验证 CAF 分块读取、裁剪至 25 秒、显式保存前的内存草稿及取消。包含实际语音面板和 AEC3 的 arm64 iPhoneOS 目标已通过无签名构建。麦克风采音、权限弹窗、扬声器播放和锁屏行为仍待签名真机验收。
