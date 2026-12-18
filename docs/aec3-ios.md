# iOS 本机回声消除

`Optional/AEC3` 提供可选 `DSHAEC3.xcframework` 和 `DSHVoiceEchoCanceller.swift`。iPhone 与 iPad 宿主可以把已取得的播放参考 PCM 与采集 PCM 一起传给 AEC3，得到滤波后的采集 PCM。宿主管理录音授权、播放、系统音频会话与路由。框架在 App 进程内完成处理。

完整验证 App 的「本机工具」提供回声消除。用户从「文件」选两段单声道 16 位 PCM WAV，填写参考延迟。App 在工作区中生成可播放和导出的 WAV，支持 16、32、48 kHz、最多 60 秒、两轨采样率和样本数相同的音频。通用模拟器回归检查了 WAV 编解码、帧末补齐和输出样本数，合成回声的抑制幅度由下方专项验收记录。 [完整验证 App](developing-ios.md#构建-iphone-和-ipad-验证宿主)

## 宿主接入

嵌入并签名 `DSHAEC3.xcframework`，将 `Optional/AEC3/DSHVoiceEchoCanceller.swift` 加入宿主 target。直接使用 C 接口时可引用 `DSHAEC3.h`。每个音频会话创建一个处理器，按时间顺序提交连续帧。接收的数据为 16、32 或 48 kHz 的单声道 `Int16` PCM，每帧 10 ms，两个输入和输出的帧长一致。将交给扬声器的 PCM 作为参考，在没有播放时以同样长度的零样本提交参考帧。

```swift
let echo = try DSHVoiceEchoCanceller(sampleRate: .hz48000)
let filtered = try echo.process(render: outputPCM, capture: inputPCM, delayMilliseconds: measuredDelay)
```

`delayMilliseconds` 是参考 PCM 提交到播放的排队时间加采集到送入处理器的排队时间，范围为 0 至 500 ms。音频路由变化、PCM 中断和切换会话时可调用 `reset()` 清除滤波历史。Swift 包装串行化内部调用，宿主保持提交顺序。C 接口接受预分配缓冲区，宿主需串行调用。把处理放在音频工作队列，模型或其他系统入口按宿主同一权限管理。 [WebRTC AudioProcessing 接口](https://webrtc.googlesource.com/src/+/refs/heads/main/api/audio/audio_processing.h)

## 源码、构建与许可证

- WebRTC AudioProcessing `2.1`，官方 tar 包 SHA-256 为 `ae9302824b2038d394f10213cab05312c564a038434269f11dbf68f511f9f9fe`，BSD-3-Clause 及 WebRTC 专利授权。使用上游 Meson 构建，通过 AudioProcessing 接口启用 AEC3。 [官方发布](https://www.freedesktop.org/software/pulseaudio/webrtc-audio-processing/)
- Abseil `20240722.0`，tar 包 SHA-256 为 `f50e5ac311a81382da7fa75b97310e4b9006474f9560ac46f54a9967f07d4ae3`，Apache-2.0。使用上游 CMake 构建，并通过各 iOS 切片私有的 pkg-config 目录供 WebRTC 编译链接。 [Abseil 发行记录](https://github.com/abseil/abseil-cpp/releases/tag/20240722.0)
- 官方源码原样构建，无第三方项目源码改动。静态库按普通链接合入 `DSHAEC3.framework`，框架只导出四个 C 函数。框架的 `Licenses` 目录随附 WebRTC 的 `LICENSE`、`PATENTS`、AudioProcessing 的 `COPYING`、Abseil 及相关上游库的许可证。NodeMobile 的 V8 在其自身框架里保留各自使用的 Abseil 版本。

Apple Silicon Mac 需要 Xcode、CMake、Ninja、Meson 和 pkg-config。测试示例需要 XcodeGen 2.49.1 或更新版本。验证使用 CMake 3.22.2、Meson 1.9.2 和 Ninja 1.13.0。

```sh
scripts/build-aec3-ios.sh
scripts/smoke-aec3-ios.sh <simulator-UDID>
scripts/smoke-aec3-ios.sh --device-build
```

## 验收

- iPad Pro 11 英寸（M5）的 iPadOS 26.3.1 模拟器使用合成 PCM 验证 40 ms 直达回声和次级反射。16、32、48 kHz 稳态回声 RMS 分别下降 28.47、27.55、27.61 dB。重置后使用独立近端信号，输出 RMS 分别保留 99.9%、99.9%、96.2%。不可用的采样率、错误的帧长和超范围延迟被拒绝。
- Xcode 27.2 构建并嵌入了 arm64 iPhoneOS 与模拟器框架。iPhoneOS 无签名 App 构建通过，框架最低 iOS 15，验证 App 最低 iOS 17。真机签名、麦克风与扬声器的实声回声、蓝牙路由和完整双向语音流程仍待设备验收。
