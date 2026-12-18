# iOS 内嵌 FFmpeg

`Optional/FFmpeg` 提供可选原生框架及 Swift 宿主工具。编解码在 App 进程的工作线程执行，直接调用官方 FFmpeg 库。宿主通过 `DSHMediaWorkspaceTool` 传入工作区和用户已选文件列表，再通过现有 `DSHHostToolDispatcher` 处理逐次审批。输出使用宿主生成的唯一文件名写入 `media-results/`。

| 操作 | 当前行为 |
| --- | --- |
| `probe` | 使用 libavformat、libavcodec 提取容器、时长、音视频轨、编解码器和尺寸，返回 JSON。 |
| `firstFrame` | 解码首个可用视频帧，用 libswscale 缩放至最长边 960 像素以内，再编码为 PNG。 |
| `audio` | 解码第一个可用音轨，用 libswresample 生成单声道 16 kHz、16 位 PCM WAV。 |
| `transcodeMPEG4` | 解码视频轨、等比缩放并用 FFmpeg 内置软件编码器输出 MPEG-4 Part 2 MP4。 |
| `transcodeH264`、`transcodeHEVC` | 使用 Apple VideoToolbox 编码视频轨，分别输出 H.264 和 HEVC MP4。系统须能为指定编码建立会话。 |

构建启用 MOV/MP4、WAV、MP3、FLAC 读取和 MP4 写入，以及 H.264、HEVC、MPEG-4 Part 2、AAC、MP3、FLAC 和部分 PCM 解码器。嵌入式 API 接收内存字节。构建关闭 URL 协议和独立进程入口，运行时禁止嵌套文件打开。单次输入最多 32 MiB，音频输出最多 60 秒，工作线程按十秒截止时间和取消标记检查。原生编解码器工作期间的中断由对应库返回的边界决定。工作区路径校验和同名输出保护沿用 `DSHWorkspace`。

转码默认只输出视频轨。`audioMode: .copyAAC` 或既有的 `preserveAAC: true` 可原样封装第一条现有 AAC 音轨。源文件须提供可用于封装的 AAC 头信息和轨道时间戳。`audioMode: .encodeAAC` 解码第一条音轨，通过 libswresample 转为 48 kHz，再调用内置 AAC-LC 编码器。单声道目标码率为 64 kb/s，其余支持的输入混合为双声道，目标码率为 128 kb/s。工作区工具的 `audioMode` 对应字符串 `videoOnly`、`copyAAC`、`encodeAAC`。

两种音频模式均用同一时间基准保留音画的相对起始时间。编码输出的轨道时间可能包含一个 AAC 预滚帧。重新编码要求音轨时间戳连续，采样参数稳定，输入采样率为 8–192 kHz，最多 8 声道。缺少音轨、编解码器不可用或时间戳无效时返回错误，`audio` 可单独导出受支持的音轨为 WAV。 [FFmpeg 音频重采样接口](https://www.ffmpeg.org/doxygen/trunk/group__lswr.html)

MP4 最长边 960 像素，音视频时间线最长 15 秒，最多 900 个视频帧和 16 MiB。视频输出使用 8 位 4:2:0。VideoToolbox 由系统选择编码资源，编码会话不可用时宿主可选择软件 MPEG-4 操作。 [FFmpeg 封装接口](https://www.ffmpeg.org/doxygen/trunk/group__lavf__encoding.html) · [FFmpeg VideoToolbox 编码器](https://ffmpeg.org/doxygen/trunk/videotoolboxenc_8c_source.html)

## 进程内命令接口

宿主可以调用 `DSHMediaCommand(media:).run(_:arguments:)`，或把 `media.commandTool` 与 `media.tool` 一同注册到 DSH 调度器。`host_workspace_media_command` 接受 `program` 和独立的 `arguments` 数组，返回 `exitCode`、`stdout`、`stderr` 和可选的工作区 `outputPath`。命令与类型化操作共享已选文件和审批。参数以数组传递，文件名中的空格保留在同一参数中。

以下数组用熟悉的命令行形式展示。输入 `sample.mp4` 须在宿主里选定。输出名由调用方选择，写到 `media-results/` 下，并使用原子无覆盖发布。

```sh
ffprobe -v error -show_streams -show_format -of json sample.mp4
ffprobe -of json -select_streams a:1 -show_entries stream=index,codec_name,sample_rate sample.mp4
ffprobe -of json -show_chapters sample.mp4
ffmpeg -nostdin -n -i sample.mp4 -an -frames:v 1 media-results/frame.png
ffmpeg -i sample.mp4 -ss 0.301 -vf 'scale=160:90' -an -frames:v 1 media-results/still.png
ffmpeg -i sample.mp4 -vn -ac 1 -ar 16000 -c:a pcm_s16le media-results/audio.wav
ffmpeg -i interview.mov -map 0:a:1 -vn -ac 2 -ar 44100 -c:a pcm_s16le media-results/interview.wav
ffmpeg -i sample.mp4 -ss 0.125 -t 0.750 -af 'volume=-6dB' -vn -ac 1 -ar 16000 -c:a pcm_s16le media-results/clip.wav
ffmpeg -i sample.mp4 -c:v mpeg4 -c:a aac media-results/video.mp4
ffmpeg -i sample.mp4 -vf 'crop=640:360:0:0,hflip,scale=320:180' -c:v mpeg4 -c:a copy media-results/cropped.mp4
ffmpeg -i sample.mp4 -vf 'scale=640:360,pad=640:480:0:60:0x202020' -c:v mpeg4 -c:a copy media-results/padded.mp4
ffmpeg -i sample.mp4 -vf 'transpose=clock,scale=360:640' -c:v mpeg4 -c:a copy media-results/portrait.mp4
ffmpeg -i sample.mp4 -r 30000/1001 -c:v mpeg4 -c:a copy media-results/cadence.mp4
ffmpeg -i sample.mp4 -ss 1.125 -t 0.650 -vf 'hflip,scale=480:270' -c:v mpeg4 -c:a aac media-results/highlight.mp4
ffmpeg -concat -i 'first clip.mp4' -i 'second clip.mp4' -c copy media-results/joined.mp4
```

- `ffprobe` 使用官方 9.1 的 `show_stream`、`show_format`、默认文本和 JSON 格式化代码。容器文件名固定为 `workspace-input`，输出最多 256 KiB。JSON 可用 `-select_streams a` 或 `v` 选择同类全部轨道，也可用 `a:N` 或 `v:N` 按容器顺序选择某一类的第 N 条轨道，序号从 0 开始，范围 0–31。所选轨道缺失时返回空数组。JSON 的 `index` 仍表示原始容器中的位置，可用 `-show_entries` 投影流或容器字段。进程入口、文件写入器及进程标准输出写入器会在链接时剔除。 [上游轨道选择语义](https://ffmpeg.org/ffprobe.html#Stream-specifiers)
- `-show_chapters` 使用上游格式化器读取所选媒体中的章节。默认文本与 JSON 可显示章号、时间基准、起点、终点和标题等章节标签。JSON 支持 `-show_entries chapter=start,end`，可与容器字段查询组合。每次最多读取 128 个章节，仍受原有输出大小限制。 [上游章节参数](https://ffmpeg.org/ffprobe.html#Main-options)
- `ffmpeg` 参数适配器映射到同一套原生 libav 转码操作。支持上述抽帧与 PCM WAV，MP4 视频编码器可用 `mpeg4`、`h264_videotoolbox` 或 `hevc_videotoolbox`，音频选择 `-an`、`-c:a aac` 或 `-c:a copy`，其中复制只接受现有 AAC。抽帧、音频导出和转码均使用一个输入文件；双输入拼接使用 `-concat`。
- PNG 抽帧在 `-i` 后接受 `-ss`，范围为 0–300 秒，精度为毫秒，同时使用 `-an -frames:v 1`。非零位置相对于容器起始时间，容器起点缺失时以第一张已解码的视频帧为基准。按视频时间基准比较显示时间戳，选择达到请求时间的第一帧，再应用空间滤镜。省略 `-ss` 或设为零会导出第一帧。缺少时间戳、到文件末尾仍找不到帧或超过现有处理时限时，返回错误并保留原文件。Swift 宿主可调用 `DSHMediaProcessor.extractPNGFrame(_:atMilliseconds:videoFilter:)`。 [FFmpeg 的输出端定位语义](https://ffmpeg.org/ffmpeg.html#Main-options)
- WAV 使用 `-vn -c:a pcm_s16le`、`-ac 1` 或 `-ac 2` 和整数 `-ar 8000` 至 `-ar 48000`。可用 `-map 0:a:N` 从用户选中的唯一源文件选择一条音轨，`N` 是从 0 开始的音频序号，范围 0–31。找不到所选音轨时返回错误。Swift 宿主可调用 `DSHMediaProcessor.extractWAV(_:options:)`，默认使用原有的单声道 16 kHz 导出行为。 [FFmpeg 音频选项](https://ffmpeg.org/ffmpeg.html#Audio-Options) · [FFmpeg 流选择](https://ffmpeg.org/ffmpeg.html#Stream-selection)
- WAV 支持在 `-i` 后使用 `-ss`、`-t` 和 `-af volume=…`。`-ss` 以所选音轨的首个解码采样为起点，接受 0–300 秒。`-t` 接受 0.001–60 秒，输入提早结束时按实际可用的采样导出。起点和终点各自舍入到最接近的输出采样帧。时间值使用最多三位小数。增益接受 0–4 倍或 −60 至 +12 dB 的数值，使用 libswresample 在量化为 PCM 前调整，达到满幅时饱和。输出仍受原有的 60 秒和工作区授权约束。 [FFmpeg 输出选项](https://ffmpeg.org/ffmpeg.html) · [FFmpeg 重采样和混音参数](https://ffmpeg.org/ffmpeg-resampler.html)
- PNG 和 MP4 的 `-vf` 通过 FFmpeg 原生 libavfilter 按顺序执行最多四个逗号分隔的 `scale=宽:高`、`crop=宽:高:x:y`、`pad=宽:高:x:y[:颜色]`、`transpose=方向`、`hflip` 和 `vflip`。尺寸和坐标使用十进制整数字面量，缩放和补边的边长为 2–960 像素，裁切矩形须位于该步输入帧内，输入单边最多 4096 像素。MP4 仍受 960 像素长边、偶数边长及既有时长和音频约束。 [FFmpeg 滤镜参考](https://ffmpeg.org/ffmpeg-filters.html)
- `pad` 将该步输入帧完整放在画布指定偏移，保留像素宽高比。默认黑色，可指定 FFmpeg 的不透明命名色或 `0xRRGGBB`。画布尺寸、输入尺寸和偏移按像素格式的色度采样对齐，常见的 YUV 4:2:0 使用偶数。超出画布或无法精确对齐时返回错误。 [FFmpeg pad](https://ffmpeg.org/ffmpeg-filters.html#pad)
- `transpose=clock` 和 `transpose=cclock` 分别顺时针和逆时针旋转像素 90°。对应的 `clock_flip` 和 `cclock_flip` 还会作垂直翻转。仍接受旧式方向 `0`（`cclock_flip`）、`1`（`clock`）、`2`（`cclock`）和 `3`（`clock_flip`）。旋转交换宽高，MP4 同时反转有效的像素宽高比。后续滤镜使用旋转后的尺寸。 [FFmpeg transpose](https://ffmpeg.org/ffmpeg-filters.html#transpose)
- MP4 支持在 `-i` 后用 `-t` 指定 0.001–15 秒的片段时长，并可用 `-ss` 指定 0–300 秒的起点，精度为毫秒。起点相对于所导出轨道的最早时间，以同一时间原点保留音画的相对位置。可与空间滤镜合用，选择 `-an` 或重编码 `-c:a aac`。源视频须有时间戳。请求保留音轨时，所选区间需要包含可解码的音频。输入提前结束时按实际内容截断。AAC 原样复制继续用于完整音轨导出。 [FFmpeg 时长与起点选项](https://ffmpeg.org/ffmpeg.html) · [帧时长接口](https://ffmpeg.org/doxygen/trunk/group__lavc__core.html)
- MP4 的输出选项 `-r` 接受 1–60 的整数帧率，或 `24000/1001`、`30000/1001`、`60000/1001`。libavfilter 的 `fps` 在空间滤镜和时间裁剪之后丢弃或重复画面。帧率网格从输出视频的首帧起算，与 AAC 音轨共用媒体时间线。末帧按画面的实际结束时间截断。可用于带时间戳的输入，仍受 15 秒、900 帧及输出大小限制。 [FFmpeg 输出帧率](https://ffmpeg.org/ffmpeg.html#Video-Options) · [FFmpeg fps 滤镜](https://ffmpeg.org/ffmpeg-filters.html#fps)
- 两者都支持 `-version` 和所示的受限日志参数。通用滤镜图、表达式、可自行读取输入的滤镜、设备捕获、通用流映射、任意 URL、标准输入管道、覆盖及系统 Shell 进程在此接口的支持范围之外。 [FFmpeg 参数参考](https://ffmpeg.org/ffmpeg.html) · [ffprobe 参数参考](https://ffmpeg.org/ffprobe.html)

### 双输入 MP4 拼接

把 `-concat` 放在参数数组首位，按播放顺序列出两个 `-i`，然后传 `-c copy`。这是本适配器的命令入口。两份 MP4 都须先经宿主选择，DSH 审批显示两条路径和输出路径。输出使用同一个原子无覆盖写入流程，两个输入总计最多 32 MiB，输出最多 16 MiB、15 秒和 900 个视频帧。解析、重封装和写入使用现有取消机制。 [FFmpeg 封装接口](https://www.ffmpeg.org/doxygen/trunk/group__lavf__encoding.html)

支持参数一致的 H.264 或 MPEG‑4 Part 2，使用 8 位 4:2:0，最长边 960 像素。每段有一个视频轨、从关键帧开始且视频时间戳连续，无重排序。两段均无音频时直接输出视频。保留音频须两段分别有一条配置一致、完整音频帧与视频起止对齐的 AAC‑LC。也可用 `-an` 输出纯视频。FFmpeg 按视频和音轨的时间基准重封装，把第二段时间戳接到第一段末尾。拼接保留压缩数据，音频接缝采用原始素材的声音。

```sh
products="$PWD/.artifacts/verification-simulator/Build/Products/Debug-iphonesimulator"
scripts/smoke-ffmpeg-concat-ios.sh <booted-simulator-UDID> "$products/DSHVerification.app" "$products"
```

iPhone 17 Pro Max（iOS 26.3）实测 H.264/AAC、纯视频和 MPEG‑4 Part 2 拼接。合成片段依次显示红色和蓝色，并依次播放 440 Hz 与 660 Hz。宿主回环实际验证 DSH 拒绝与批准、不匹配或未选文件拒绝、取消以及既有输出保护。桌面 `ffprobe` 独立核对输出 40 个 H.264 包和 75 个可播放 AAC 包，压缩负载摘要与源包按顺序一致，两条轨道时间戳连续。两套 arm64 原生框架已链接，签名真机运行待验收。

### 精确时间抽帧验收

iPhone 17 Pro Max 模拟器使用两个真实的内嵌版本解码含 B 帧的三色视频。检查包含 0.100 秒的边界帧、0.101 秒的下一帧、非零容器起点、音频早于视频的文件，以及滤镜输出像素和尺寸。实际 DSH 转发了两次同类命令，分别拒绝和批准。批准后生成目标 PNG，拒绝、时间越界和取消均通过相应检查。两个 arm64 真机切片也完成链接。

```sh
products="$PWD/.artifacts/verification-simulator/Build/Products/Debug-iphonesimulator"
scripts/smoke-ffmpeg-timestamped-frame-ios.sh <booted-simulator-UDID> "$products" Examples/VerificationApp/Engine
```

可用 `DSH_FFMPEG_TIMESTAMP_SIM_FRAMEWORK` 指定 FFmpeg 9.0.2 的模拟器框架路径。

## 构建与验证

在 Apple Silicon Mac 上使用 Xcode 和项目的 XcodeGen、Node 工具链。测试脚本还使用本机 FFmpeg 将纯色画面和合成正弦波生成 MP4 夹具。

```sh
scripts/build-ffmpeg-ios.sh
scripts/smoke-ffmpeg-ios.sh <simulator-UDID>
scripts/smoke-ffmpeg-ios.sh --device-build
```

脚本构建最低 iOS 15 的 arm64 设备与模拟器动态 XCFramework。独立示例的最低系统为 iOS 17。生成的框架和测试包存放在 `.artifacts/`。接入其他 App 时嵌入并签名 `DSHFFmpeg.xcframework`，将 `DSHMediaWorkspaceTool.swift` 和 `DSHMediaCommand.swift` 加入已有 `DSHRuntime` 依赖的宿主 target，再注册 `tool` 和 `commandTool`。

- iPhone 17 Pro Max 模拟器的 iOS 26.3.1 实测读取 H.264/AAC 元数据、输出 PNG 和单声道 WAV，并通过 MPEG-4 Part 2、VideoToolbox H.264 和 VideoToolbox HEVC 生成 MP4，重新探测时长、解码并核对 1024×576 到 960×540 的缩放。测试覆盖时长上限、取消、DSH 审批和工作区 MP4 写入。模拟器结果确认 VideoToolbox 接口可用，真实设备的硬件编码路径待验收。
- 同一模拟器实测 H.264/AAC MP4，验证音轨领先和延迟两种时间关系、保留音轨时长、缺少 AAC 时的错误，以及 DSH 审批后的带 AAC 工作区 MP4。
- iPhone 17 Pro Max 模拟器的 iOS 26.3.1 实测将延迟 250 ms 的 32 kHz 单声道 PCM 和领先 250 ms 的 44.1 kHz 双声道 PCM 转为 48 kHz AAC。重新解码验证合成信号，检查音轨终点误差在 3 ms 内，覆盖缺少音轨、音轨超过 15 秒及 DSH 逐次审批写入 MP4。
- iPhone Air 模拟器实测 `ffprobe` 的官方 JSON 和默认文本输出、多次调用、字段和音轨选择，以及 `ffmpeg` 命令生成 WAV、MP4、审批后写入 PNG。测试还覆盖拒绝审批、未选择文件、出界路径、外部源和输出同名保护。
- iPhone 17 Pro Max 模拟器使用双音轨 MOV 和交错排列的双音视频轨样本运行实际 `DSHMediaCommand`，确认 `a:1` 选择双声道音轨、`v:1` 选择第二条视频轨，同时保留容器原始轨号。不存在的轨道返回空数组，拒绝非法轨号与未选择的媒体。复验可运行 `scripts/smoke-ffprobe-selection-ios.sh <booted-simulator-UDID> <simulator-build-products>`。
- iPhone 17 Pro Max 模拟器的实际命令使用 9.1 和 9.0.2 读取带章节的 MP4，核对两章的起止时间、中英文标题、默认文本、JSON 字段投影与空章节。每个版本通过同一组 10 项检查。两版的 iPhoneOS 和模拟器 arm64 切片均已链接，验收后的框架已写入各自的构建目录。
- iPhone Air（iOS 26.3）实测依次裁切、水平翻转、垂直翻转和缩放。读取生成的 48×32 PNG 和 MPEG-4 首帧，核对四个位置的像素颜色，检查 MP4 保留延迟 AAC 及视频时长。测试覆盖 DSH 单次审批后导出缩放 PNG、非法或越界裁切、能够自行读取资源的滤镜、未选择媒体，以及拒绝后的工作区无输出。包含 libavfilter 的 arm64 iPhoneOS 框架已构建。
- iPhone Air（iOS 26.3）实测从 310 ms 起裁出 225 ms 的 WAV，逐采样对照 +6.020 dB 的增益结果。测试还覆盖静音、满幅饱和、输入提前结束、超过 60 秒处开始裁剪、拒绝非法参数与同名输出，以及 DSH 批准和拒绝裁剪 AAC 音轨。包含音频剪辑的 arm64 iPhoneOS 框架已构建。
- iPhone Air（iOS 26.3）从包含 B 帧的 H.264 源文件裁出 650 ms 的片段，用像素颜色核对起始画面与滤镜效果，并验证延迟 AAC、片段内重编码音调、EOF、取消和输出保护。通过 VideoToolbox H.264 输出检验了无音轨剪辑。内嵌 DSH 实测审批放行并导出 400 ms 的 MP4，拒绝审批后没有写入。arm64 iPhoneOS 框架已构建。
- iPhone Air（iOS 26.3）实测四个命名方向及其数值别名的 PNG 四角像素，确认旋转、裁切、缩放可组合。MP4 从 128×80 变为 80×128，像素宽高比由 2:1 变为 1:2，并保留原 AAC 延迟和视频时长。内嵌 DSH 单次审批后写入旋转且保留音轨的 400 ms 片段。非法参数、越界裁切和拒绝审批均未写入。设备及模拟器 arm64 框架均已构建。
- iPhone Air（iOS 26.3）实测从同一 MOV 选择第二条音轨，把 48 kHz 重采样到 44.1 kHz，校验 WAV 头、左右声道的 440 Hz 和 880 Hz 频率、立体声增益和静音。DSH 单次审批后导出的 205 ms 片段与原输出逐采样对照。测试覆盖缺失音轨、未选择的媒体、超时长输入、非法参数和拒绝审批。设备及模拟器 arm64 框架均已构建。
- iPad Pro（iPadOS 26.3.1）调用实际 FFmpeg 框架，验证有色补边、背景像素、内容位置、旋转与缩放组合，以及 MP4 的像素宽高比、AAC 和时间戳。回环 DSH 验证同一工具的拒绝与批准。命令边界覆盖越界、色度未对齐和同名保护。
- arm64 iPhoneOS 真机目标的命令示例 App 和动态框架均已无签名构建。签名安装和真实设备处理待验收。
- iPhone 17 Pro Max 模拟器实测 12 fps 转成 6 fps、`30000/1001` 和 24 fps，逐帧验证输出时间戳及领先或延迟 AAC 的相对位置。内嵌 DSH 单次审批后，将旋转并缩放的 400 ms 视频片段以 25 fps 写入工作区，拒绝审批时无输出。也验证了 VideoToolbox H.264 的指定帧率输出，以及非法参数和超长文件拦截。设备与模拟器框架均已构建。

## 版本与授权

通用配置默认使用官方 FFmpeg 9.1，归档 SHA-256 为 `1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433`。核验了官方 RSA 发布签名指纹 `FCF986EA15E6E293A5644F10B4322F04D67658D8`。构建显式关闭 GPL、version3 和 nonfree 部件。动态框架包含 LGPL 2.1 文本、上游许可说明和源码版本记录。对外分发时应附对应源代码、构建过程和许可文件，并按实际分发形式满足 LGPL 重新链接要求。 [FFmpeg 发布与签名](https://ffmpeg.org/download.html) · [FFmpeg 许可](https://ffmpeg.org/legal.html)

需要匹配 Fish Pocket 的参考版本时，显式构建官方 FFmpeg 9.0.2。产物默认写入独立的 `.artifacts/ffmpeg-ios-9.0.2/`。源码归档固定为 `8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e`。两种版本都可通过构建脚本最后的目录参数指定单独的工作目录。离线构建使用 `DSH_FFMPEG_OFFLINE=1` 和该目录中已缓存的对应归档。 [官方 9.0.2 源码](https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz) · [官方签名](https://ffmpeg.org/releases/ffmpeg-9.0.2.tar.xz.asc) · [官方 Git 标签](https://github.com/FFmpeg/FFmpeg/releases/tag/n9.0.2)

```sh
DSH_FFMPEG_VERSION=9.0.2 scripts/build-ffmpeg-ios.sh
scripts/smoke-ffmpeg-version-ios.sh .artifacts/ffmpeg-ios-9.0.2 9.0.2
```

版本验收脚本核对框架的源码记录、包版本及 Mach-O 平台，并链接两个小型原生探针。传入已启动的 iPhone 模拟器 UDID 作为第三个参数时，脚本直接运行模拟器探针，读取实际 FFmpeg 库版本并调用上游 `ffprobe` 的 JSON 格式化器解析合成 WAV。

9.0.2 归档已用同一官方 RSA 指纹验签。Xcode 27.2 构建并链接了两个 arm64 切片，iPhone 17 Pro Max 模拟器实测报告版本为 9.0.2，原版 `ffprobe` 读出合成 WAV 的 PCM16 和 8 kHz 采样率。真机切片的本轮验收范围为构建和链接。滤镜源根据 libavfilter 的版本设置色度采样位置，9.1 的设备与模拟器头文件均通过编译器检查。
