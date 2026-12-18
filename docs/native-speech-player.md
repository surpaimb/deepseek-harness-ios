# 本机朗读

宿主在用户选择朗读后调用 `NativeSpeechPlayer.speak`。语音由系统合成。此接口不读取麦克风或语音识别权限，也不会将所选文字交给 DSH 模型服务。iOS 使用系统独立管理的朗读音频会话。 [AVSpeechSynthesizer](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer)

```swift
let player = NativeSpeechPlayer()
let playback = Task {
    try await player.speak(selectedText, voice: .language("zh-CN"))
}

// Invoke this from the host's stop action.
player.stop()
```

`availableVoices(language:)` 返回系统公布的语音标识、名称与 BCP 47 语言。宿主可用 `.identifier(voice.id)` 采用用户选中的语音。没有对应语言或标识时返回 `voiceUnavailable`，由宿主决定是否提示用户换用系统默认语音。 [AVSpeechSynthesisVoice](https://developer.apple.com/documentation/avfaudio/avspeechsynthesisvoice)

`speak` 等到讲话结束才返回。同一个实例同时朗读一段文字。调用 `stop()`、调用 `playback.cancel()` 或 iOS App 进入后台会清理当前朗读并报告取消。宿主切换账号或离开会话时也可使用同一停止接口。系统合成器报告取消时返回 `interrupted`。

```bash
mkdir -p .artifacts
xcrun swiftc -parse-as-library Sources/DSHRuntime/NativeSpeechPlayer.swift Examples/SpeechSmoke.swift -o .artifacts/speech-smoke
.artifacts/speech-smoke
```

该命令在 macOS 核对语音目录查询、输入验证，以及预先取消任务后的状态。运行不会开始播放。iOS 真机扬声器、可听朗读及运行中打断留待设备验收。
