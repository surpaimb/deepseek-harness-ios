# 原生语音对话

通用验证 App 提供轮流录音和朗读。点击麦克风后，系统检查语音识别和麦克风权限。录音最长 25 秒，可随时停止或取消。录音停止后，Speech 使用设备上支持所选语言的模型进行转写。编辑或确认转写文字后，点击发送才会把文字交给当前 DSH 会话。点击扬声器会用系统语音朗读最新的助手回复。 [Apple 的设备端语音识别](https://developer.apple.com/documentation/speech/sfspeechrecognitionrequest/requiresondevicerecognition) · [Apple 的语音权限要求](https://developer.apple.com/documentation/speech/asking-permission-to-use-speech-recognition)

`project.voice.yml` 提供 `NSMicrophoneUsageDescription` 和 `NSSpeechRecognitionUsageDescription`。宿主可通过 `NativeVoiceCapture.record(locale:onPhase:)` 接入录音和转写，用 `stopRecording()` 完成当前片段，或取消所属任务以丢弃片段。`NativeSpeechPlayer.speak` 朗读宿主选定的回复，`stop()` 停止朗读。

轮流录音在前台运行，录音仅存在于 App 的受保护临时目录。识别结束或取消时删除本次音频，下次启动录音也会清理异常退出留下的旧片段。系统音频中断或输入设备断开会停止录音。通用宿主在语音识别不可用时反馈状态，文本输入仍可使用。原有 [AEC3 文件处理能力](aec3-ios.md) 支持选定的两段 PCM WAV。

宿主也可为会话或 Bot 录制或导入独立语音便笺，并提供试听、显式保存和删除。普通语音转写沿用会话原来的录音生命周期。 [语音便笺接入](voice-notes-ios.md)

## 实时采音和朗读

完整验证 App 在装有 AEC3 的 iOS 18 及更新版本上提供「实时语音」。点击开始后，麦克风和设备端转写引擎在当前界面启动。采音期间，可点击扬声器播放最新回复片段，每次至多 8 秒。再点停止会停止采音并返回转写草稿，仍由用户编辑和发送。实时采音最长 25 秒，音频帧仅存于内存。

`DSHLiveVoiceSession.listen(locale:onPhase:)` 打开采音并返回文字。`speak(_:)` 把系统合成的 PCM 交给 `AVAudioPlayerNode`。播放混音节点的采样在实际渲染时取得。麦克风与播放各用一个预分配环形缓冲区，按同一单调时钟补齐 10 毫秒帧。工作队列以系统音频延迟估值运行 AEC3，再把滤波 PCM 交给 `requiresOnDeviceRecognition` 转写请求。播放期间缺少同步参考时丢弃对应采样，持续缺失或缓冲溢出会结束本次采音。 [Apple 的 PCM 合成接口](https://developer.apple.com/documentation/avfaudio/avspeechsynthesizer/write(_:tobuffercallback:)) · [AEC3 帧接口](aec3-ios.md)

已接入 16、32 和 48 kHz 的单声道处理。系统输入可为一或二声道 Float32，双声道转为单声道。音频路由变化、系统中断、进入后台和离开界面会结束本轮。设备不满足实时音频条件时，可以使用轮流录音。

## 验收

1. 在签名的 iPhone 或 iPad 上打开已连接的会话，点击语音入口和麦克风图标，验证本机语音模型可用和系统授权提示。
2. 录入短句后停止，核对转写预览可以修改。点击发送，验证会话只收到修改后的文字。点击扬声器，确认朗读最新一条助手回复。
3. 分别验证拒绝或撤销权限、切到后台、录满 25 秒、来电中断和输入路线变化。核对系统录音指示、临时录音清理与再次录音的恢复情况。

实时链路的合成音频验收在 iPhone Air 模拟器完成。450 对分块采样正确配对，48 kHz 回声稳态下降 27.61 dB，并验证溢出和缺参考拦截。含完整语音控件及 AEC3 的独立 iPhoneOS 目标编译通过。真机麦克风及扬声器的实际回声衰减、语音质量、蓝牙路由和中断仍待验收。实时功能处理本机会话的麦克风与 TTS 播放，语音转写后发送当前 DSH 会话。
