# Fish Pocket 功能与 iOS 验收对照

## 参考基线

源码参考固定为 Fish Pocket `c93916505efea46cbdc42fb6a85acab30a2141f9`，提交时间为中国标准时间 2026 年 12 月 12 日 00:19:56。架构在一个 App 进程里运行官方 DSH，SwiftUI 通过本地 HTTP RPC 和 WebSocket 连接引擎，工作区、命令适配和系统能力由 iOS 端实现。参考仓库的部署目标为 iOS/iPadOS 17 和 watchOS 10。源码快照晚于当前 App Store 版本。 [提交](https://github.com/imsai-sh/fish-pocket/commit/c93916505efea46cbdc42fb6a85acab30a2141f9) · [架构](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/docs/architecture.md) · [工程配置](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/app/project.yml)

Fish Pocket 的 `LICENSE` 在 MIT 正文后附有优先适用的条款。商用须事先取得作者书面许可，公开分发改造版还要求先提交 issue 并依条款注明出处。吉祥物等素材采用独立许可。本项目以功能和架构作为参考，独立实现 iOS 适配。参考项目列出的 DSH、运行库和第三方组件各自适用独立许可，具体选用版本以本项目的依赖锁和许可证记录为准。 [LICENSE](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/LICENSE) · [第三方声明](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/THIRD_PARTY_NOTICES.md)

中国区和美国区 App Store 在核对日均显示 `1.2.2`，设备最低要求为 iOS/iPadOS 17。下表按中国标准时间记录中国区「版本历史记录」，用于追踪公开宣称的能力。 [中国区](https://apps.apple.com/cn/app/id6830703602) · [美国区](https://apps.apple.com/us/app/id6830703602) · [Apple 版本查询](https://itunes.apple.com/lookup?id=6830703602&country=cn)

| App Store 版本 | 日期 | 与运行时范围相关的变更 |
| --- | --- | --- |
| 1.0.0 | 2026-11-07 | 首版，版本记录无细目。 |
| 1.0.1 | 2026-11-09 | 社区插件目录、安装、第三方插件兼容性、原图附件。 |
| 1.1.0 | 2026-11-11 | Python、主屏幕和锁屏小组件、控制中心、Siri 和快捷指令、插件目录缓存。 |
| 1.2.0 | 2026-11-14 | Bot 私聊、群组、调度，DSH/Codex/Claude Code 远程会话，连接器，Watch 进度和审批，本机能力，FFmpeg、重开恢复。 |
| 1.2.1 | 2026-11-22 | iCTRL 跨 App 操作和录制、Mini Apps、DeepSeek 历史导入、智能体团队、插件创造模式、分享扩展投稿到会话/Bot/群组。 |
| 1.2.2 | 2026-12-04 | 生图、语音通话与消息、运行中追加输入、Siri 打开 Bot 和 Mini App、本地和远程文档预览。 |

## 能力及验收

通用运行时按官方 DSH 的 iOS 执行能力与 Fish Pocket 的系统功能逐项验收。宿主通过 Swift 或标准 ACP 接入。 [宿主接入](host-integration.md) · [官方文件和 Bash 工具](execution.md)

「接入位置」说明功能在共享运行时、宿主扩展或伴随服务里的归属。每项设备验收记录单独写明项目提交、宿主、系统版本、机型、签名类型、结果及证据。复现上游 API、Windows 测试、iOS 模拟器和签名真机属于四种验收记录。表内的验收条件用于本项目，Fish Pocket 的演示与版本记录是参考证据。

### 主要组件接入核对

通用验证 App 的 `scripts/prepare-example-ios.sh --fish-pocket-reference` 配置在同一完整包启用下表的参考版本。arm64 模拟器与 iPhoneOS 产物各通过 20 项包内核对，检查包括二进制、包元数据、资源、原生符号与随包声明。实测范围按各组件和平台记录。 [参考配置](node-ios.md#完整参考版本宿主)

| Fish Pocket 参考组件 | 本项目版本或实现 | 实际接入位置和范围 |
| --- | --- | --- |
| DeepSeek Harness 0.2.2-rc.5 | 官方 0.2.2-rc.5 | 通用 App 内嵌引擎、工具和 ACP。完整配置运行版本、帮助、默认配置与官方 Headless 单次任务，支持文本及 JSON 输出。 [依赖锁](../engine/package-lock.json) · [CLI](official-cli-and-ds-bot-ios.md) |
| digidem nodejs-mobile 24.20.0-0 | 可选官方 24.20.0-0，通用 App 默认使用按锁定 Digidem 移植配方本机重建的 24.23.0-0 | 可选版本固定官方发布包、两套 arm64 切片及许可证。完整参考配置可同时加载 CPython 3.15.2 与 FFmpeg 9.0.2。默认版本已通过 iPhone 和 iPad 模拟器回归。 [构建、许可和可选配置](node-ios.md) |
| just-bash 3.6.2 | 3.6.2 | 官方 Bash 工具和受限工作区。 [依赖锁](../engine/package-lock.json) · [命令范围](execution.md) |
| CPython 3.15.2 | 完整 App 默认使用 Python.org 原生 CPython 3.15.2，备用为 BeeWare 3.14.10，工作区 Worker 使用 Pyodide 内的 CPython 3.14.2 | iPad 模拟器验证原生 pip 安装随包和从 Files 选定的纯 Python wheel。确认包名、版本及 SHA-256 后，当前账号和工作区的隔离 Worker 可实际导入。测试覆盖快照替换、损坏副本移除和 DSH 批准与拒绝。在线索引、`venv` 和新增 C 扩展待接入。 [原生构建](cpython-ios-proof.md) · [工作区脚本](workspace-python-ios.md) |
| FFmpeg 9.0.2 | LGPL 动态框架，通用 App 默认 9.1，完整 9.0.2 配置可选 | 两个版本均构建两套 arm64 切片，并在 iPhone 模拟器实测上游 WAV 探测、指定音视频轨、MP4 章节及经 DSH 审批的按时抽帧。9.0.2 完整配置已在 iPad 模拟器执行 `ffprobe -version` 和原生工具审批。默认版本另实测 WAV 裁剪与增益、MP4 转码及无重编码拼接、时间裁剪、帧率和几何变换。通用滤镜图和网络输入待接入。 [命令与构建](ffmpeg-ios.md) · [完整宿主验收](verification-native-media.md) |
| libgit2 1.9.7 | libgit2 1.9.7 与 `isomorphic-git` 1.45.10 | 静态链接原生 libgit2。支持 HTTPS 浅层快照、检出、受审快进推送、历史、packfile、两提交单文件比较、三方预览和独立工作区合并。松散对象仓库可发布本机双父合并到新分支，再按需快进当前分支。私有 HTTPS 仓库可使用来源绑定的 Keychain 凭据，推送确认核对旧 SHA、新 SHA 和分支。 [原生 Git](native-git-ios.md) · [命令范围](execution.md) |
| SwiftTerm 1.10.0 | 1.10.0 | 完整 App 的工作区终端连接真实 DSH。独立宿主也可复用。 [接入与许可](swiftterm-ios.md) |
| SwiftMath 1.7.3 | 1.7.3 | 完整 App 提取单个公式并原生排版，需回退的公式走本地 KaTeX。 [依赖锁与许可](native-math-ios.md) |
| KaTeX 0.18.7 | 0.18.7 | 通用宿主支持离线回复公式，随包携带 WOFF2 字体。 [接入与许可](math-rendering.md) |
| pnpm 11.28.5 | App 端与构建机均使用 pnpm 11.28.5 | 端内运行官方 pnpm 安装锁定的数据依赖。`diff@9.0.0` 和 `semver@7.8.6` 可离线打包并导入同一 QuickJS 插件库，分别在 iPhone Air 和 iPad Pro 模拟器通过嵌入式 DSH 审批及实际执行。通用 npm 生命周期脚本、原生扩展和任意 npm 插件待接入。 [实测离线 pnpm](offline-pnpm-ios.md) · [npm 插件构建](../tooling/quickjs-npm/README.md) |
| DS Bot 0.4.7 | 上游 0.4.7 群组邀请与搜索模块、`DSHBots` 和 Telegram Bot API 适配器 | 支持群组邀请、本机多成员顺序回复、重开继续和按群组搜索历史。Telegram 适配器经批准导入选定聊天及话题，并在独立确认后发回同一回合的回复。完整 Web 插件和其余外部平台待接入。 [DS Bot](official-cli-and-ds-bot-ios.md) · [顺序群聊](ordered-bot-round-ios.md) · [Telegram](telegram-bot-ios.md) |
| dsh-image-gen 0.11.4 | 原版 Studio 模型规格、图库 ZIP、画布选区、Handraw 提示词与原生图片服务 | 图库可将多张原图、便笺和笔触组合，保存为可重开的分层项目，或导出 PNG。选中图层可作为合成图或独立 PNG 加入会话草稿。随包插件可审阅单个所选图层、打包图库、读取模型规格及离线检索 435 条 Handraw 提示词。其余社区案例通过上游图库浏览。生成和编辑使用配置的 HTTPS 服务。 [原版 Studio](reviewed-image-studio-ios.md) · [生成](native-image-generation.md) · [编辑](native-image-editing.md) · [图库](image-gallery-ios.md) |
| dsh-session-delete 0.14.1 | 上游 0.14.1 Cordis 列表处理与私有会话回收站 | App 可启用随包插件，按当前工作区索引读回收站。App 可移入、恢复并继续会话，对符合条件的会话支持确认后逐条永久删除。 [回收站](session-trash.md) · [随包插件](reviewed-plugins-ios.md) |
| Simple Icons 16.37.0 | 16.37.0 | 包含 GitHub、Google Drive、Linear、Notion 四个连接器图标。 [来源与许可](connector-icons.md) |
| Page Agent 1.12.4 | `@page-agent/ui` 和 `@page-agent/page-controller` 1.12.4 | 状态面板使用上游 UI，隔离的控制器返回可见结构与横纵视口范围。宿主审批读取、滚动主文档和指定区域、填写、单选和点击。 [接入](browser-tools.md) |
| ai-motion 0.4.8 | 原始 `ai-motion` 0.4.8、UIKit 轮廓与指针 | WebGL 边框与活动面板在隔离效果视图中运行。系统减少动态效果时使用静态原生反馈。 [接入](browser-tools.md) |
| React 18.3.1 | React/React DOM 18.3.1、Scheduler 0.23.2 | 默认验证 App 的小应用工作室随包提供离线资源，实测 React Hook、点击交互和原 ID 更新。 [依赖锁与许可](mini-app-react.md) |
| Sucrase 3.35.1 | 3.35.1 | 在默认验证 App 内编辑或导入小应用源码，iOS 端编译 JSX、TSX 和 TypeScript，安装前需要宿主确认。 [依赖锁与许可](mini-app-react.md) |
| WebRTC AudioProcessing 2.1 | 2.1 | 完整 App 支持 PCM WAV 回声消除及 iOS 18+ 前台边听边播。实时管线用播放混音作参考，并将滤波后的语音交给设备端转写。真机声学和路由待验。 [构建与许可](aec3-ios.md) · [实时语音](native-voice-conversation.md) |
| Abseil 20240722.0 | 20240722.0 与 NodeMobile 自带的 V8 修订 | 实际 arm64 设备和模拟器包均已复核两份 Abseil 许可与 AEC3 的 WebRTC 声明。NodeMobile 许可随 Engine，AEC3 许可随框架。 [构建与许可](aec3-ios.md) |

### 当前项目

| 范围 | 已有位置 | 验收边界 |
| --- | --- | --- |
| 官方 DSH 会话、增量事件、审批读文件、取消、历史恢复 | `engine/runtime.mjs`、`engine/transport.mjs`、`engine/persistence.mjs`、`engine/workspace.mjs`、`Sources/DSHRuntime/` | iPhone 和 iPad 模拟器已验证内嵌引擎冷启动、流式回复、审批和强制退出恢复。真实模型、设备挂起及签名安装待测。 |
| 提问、计划和子智能体 | `engine/runtime.mjs`、`engine/host-tools.mjs`、`Sources/DSHRuntime/DSHHostTools.swift` | Windows 已测结构化提问、计划审核、一次进程内委派，以及宿主工具审批后回调。子智能体主动消息和协作计划待对齐。 |
| 工作区、附件和 Files | `DSHWorkspace`、`DSHImageAttachment`、`MobileAttachmentStore` | 支持文件导入导出、PNG/JPEG 模型输入、工作区图片审批、账号私有存储和带图会话迁移。DeepSeek 网站历史的图片原件支持另见导入说明。 [接入说明](conversation-input.md) |
| 排队和插话 | `DSHLiveInput.swift`、`engine/live-input.mjs` | 使用官方 DSH 的下一步和下一轮队列。支持查看、改写纯文本、移除和移动排队消息。文本插话和处理顺序已通过回环工具审批测试。 |
| 终端与会话归档 | `engine/execution/`、`engine/terminal.mjs`、`engine/persistence.mjs` | 官方 Bash、文件工具和本机 Git 共用工作区。已测命令、管道、重定向、取消、超时及根会话归档往返。DeepSeek v3 ZIP 和旧版导出可导入并续聊。 |
| Node.js 嵌入 | `scripts/build-node-ios.sh`、`Sources/DSHRuntime/DSHEmbeddedRuntime.swift`、`Examples/VerificationApp/` | 本机完成 Node.js `24.23.0` 构建，iPhone 和 iPad 模拟器已在 App 内读取运行版本。 [工具链](node-ios.md) |
| 模型与凭据 | `engine/providers.mjs`、`Sources/DSHRuntime/DSHCredentials.swift` | DeepSeek API Key 和三种兼容接口都使用官方 DSH 适配器。Windows 夹具已测模型流。EtherGate 提供固定端点，Apple Keychain 和真实账号需单独测试。 |
| iOS 系统能力 | `Sources/DSHRuntime/NativeCapabilities.swift` 与配套文件 | 提供日历与提醒事项读写、联系人、OCR、选定文件或照片、本机音频转写、单次定位、只读步数、一次性与每周闹钟。隔离 WebKit 支持已批准来源的导航和页面读取，并可由宿主逐次确认普通文本填入和非提交按钮操作。 [原生动作验收](native-actions.md) · [闹钟](native-alarms-ios.md) |
| 宿主 | `Examples/VerificationApp/`、`Examples/Capacitor/`、[宿主接入](host-integration.md) | 共享 Swift Package 部署目标 iOS 15，最小宿主 iOS 17。独立宿主可验证建会话、工具审批和重启恢复。各 App 的界面和账号由接入方验收。 |

后续各表中未列入本节的能力处于待实现或依赖条件待验证状态。

### DSH 会话和工作区

| 能力 | Fish Pocket 代码或记录 | 接入位置和依赖 | 本项目验收条件 |
| --- | --- | --- | --- |
| 创建会话、流式输出、工具调用 | `engine/boot.mjs`、`app/DshIOS/Core/EngineClient.swift`、`StreamMux.swift` | 共享运行时的 DSH worker、RPC、事件流，用户的模型服务 | 用同一 `sessionID` 收到分段响应、结构化工具请求及终态。在本机网关关闭外部设备访问后复测。 |
| 工具审批、提问和计划 | `docs/webui/conversation.md` | 共享运行时的交互事件与回复接口，宿主展示和用户身份 | 允许单次本机操作，拒绝一次并检查无副作用。对计划和提问回传结构化答案，重复提交相同审批 ID 不能再次执行。 |
| 中断、追加输入和重开 | `docs/webui/conversation.md`、1.2.0、1.2.2 | DSH 取消和持久化输入队列 | 在等待工具审批期间追加、编辑、删除排队项，移动消息到下一步。强退后恢复历史和审批状态。 [接入说明](conversation-input.md) |
| 子智能体与团队计划 | `docs/webui/parity.md`、1.2.1 | DSH 的子会话、团队事件、工作区隔离 | 启动两个子智能体，检查独立上下文、父会话汇总、取消和共享计划。 |
| 工作区、附件、文件读写和终端 | `docs/webui/shell.md`、`native/root/` | 本机工作区和文件接口，统一路径和权限，宿主呈现 | 创建两个项目，保存附件并读取，比较终端和文件工具结果。验证相对路径、权限拒绝、越出工作区、两个项目和两个 App 数据隔离。 |
| 回复公式 | `THIRD_PARTY_NOTICES.md` | `DSHMath` 和 SwiftMath 1.7.3 | 默认验证 App 用 SwiftMath 原生排版，中文及需回退的宏使用离线 KaTeX。 [回复公式](math-rendering.md) · [原生公式](native-math-ios.md) |
| 导入、导出和 DeepSeek 历史 | `docs/export-format.md`、`app/DshIOS/Models/DeepSeekImport.swift`、1.2.1 | 共享运行时会话归档和宿主文件选择器 | iPhone 和 iPad 模拟器通过系统 Files 验证预览无写入、勾选其他分支、重复导入去重，以及重启后分别继续当前与所选分支。另已验证当前分支的 PNG 原件恢复与导出。Mac 官方 DSH 验证 PNG/JPEG 规范化和视觉模型回放。 [导入范围](deepseek-history-import.md) |
| 会话回收站 | `@xrn1997/dsh-session-delete`，参考组件 0.14.1 | 共享运行时的私有日志、工作区作用域和 Swift `DSHClient` | 已关闭会话可以移入、列出和恢复。经确认可永久删除符合条件的文本或带图会话，回收独占的私有图片副本。共享图片和原始工作区文件保留。仍有子智能体会话或调度引用的记录可恢复。 [回收站](session-trash.md) |
| 会话长图 | 参考版 README 会话分享 | `DSHConversationShareImage` 与系统分享面板 | 从当前工作区的已结束轮次中选择文本，生成本机 PNG。预览核对所选轮次、预设的凭据遮盖和系统分享交接。 [宿主接入](conversation-input.md#选取会话轮次并分享长图) |

会话和工作区证据。 [官方 Web UI 对照](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/docs/webui/parity.md) · [会话协议](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/docs/webui/conversation.md) · [导出格式](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/docs/export-format.md)

### 本机执行

| 能力 | Fish Pocket 代码或记录 | 接入位置和依赖 | 本项目验收条件 |
| --- | --- | --- | --- |
| 嵌入式 Node 和工作线程 | `scripts/fetch-nodejs-mobile.sh`、`engine/main.mjs`、`engine/runtime/direct.mjs` | 共享运行时的签名 XCFramework 和 worker，分别构建模拟器和真机切片 | 在 App 内读取 Node 版本并启动 DSH，测线程退出、单 worker 错误与重启。分别记录实际架构和内存。 |
| Shell 基础命令 | `engine/runtime/shell.mjs`、`shell-pool.mjs`，参考实现采用 just-bash | 共享执行接口和工作区路径映射 | 用固定文件验证 `pwd`、`ls`、`cat`、`mkdir`、`cp`、`mv`、`grep`、`rg`、`sed`、`awk`、`jq`、`curl`、管道及重定向。逐条记录输入、输出、退出码及网络前提。 |
| 终端界面 | `THIRD_PARTY_NOTICES.md` | SwiftTerm 1.10.0 和现有工作区终端 | iPad 模拟器实测真实 DSH 参数、stdin、stdout、stderr、退出码、取消与超时。用户在原生表单提交命令，SwiftTerm 显示输出与滚动记录。 [终端视图](swiftterm-ios.md) |
| Node 命令 | `engine/runtime/direct.mjs` | 构建时登记的 Node Worker 程序 | iPad 实测内嵌 Node 版本，并从宿主终端和经审批的 Bash 实际运行随包程序。回归覆盖 `node --version`、UTF-8、输出、退出、截止时间和取消。任意 Node 工作区程序及第三方 npm 安装待接入。 [Node 程序](node-programs.md) |
| 工作区 JavaScript | `engine/runtime/direct.mjs`、`docs/webui/shell.md` | 可选 QuickJS 解释器和已选源文件快照 | iPhone 模拟器实测源文件快照、审批、UTF-8、输出截断、内存限制、取消和后续执行。该适配提供标准 ECMAScript 和有限的宿主输入输出。 [本机 JavaScript](quickjs-ios.md) |
| pnpm | `engine/runtime/direct.mjs`、`scripts/build-engine.sh` | 构建机与 App 端使用 pnpm 11.28.5、锁文件和离线缓存 | 已实测端内安装、读取和移除锁定的数据依赖，端内签名技能包另提供安装、版本和依赖管理。 [离线 pnpm](offline-pnpm-ios.md) · [端内包管理](device-skill-package-manager.md) |
| Python 与 pip | `native/python/`、`scripts/fetch-python.sh`、1.1.0 | CPython XCFramework、标准库、工作区工具和端内 pip | iPhone 模拟器实测离线 pip、工作区脚本的标准输入和取消。iPad 模拟器实测随包 `idna`、`wcwidth` 与 Files 用户选择的纯 Python wheel 安装、隔离导入及移除。验证了跨账号和工作区拦截、快照替换及损坏包移除。`venv`、在线索引和第三方 C 扩展待接入。 [CPython 与 pip](cpython-ios-proof.md) · [工作区脚本](workspace-python-ios.md) |
| Git | `native/git/`，参考实现使用 libgit2 | `isomorphic-git` 工作区命令和原生 libgit2 工具 | 支持本地提交、快进合并、packfile 历史、经审批的两提交单文件比较和独立工作区三方合并。iPhone 模拟器的文本与权限位补丁和桌面 Git 逐字节一致。真实远端写入及共用工作树事务的原地非快进合并待完成。 [执行范围](execution.md) · [原生 Git](native-git-ios.md) |
| FFmpeg 与 ffprobe | `native/ffmpeg/`、`scripts/build-ffmpeg.sh`、1.2.0 | 动态框架 FFmpeg 9.1 与经审批的工作区命令 | iPhone 模拟器实测 WAV 音轨选择、8–48 kHz 重采样、时间裁剪、增益、MP4 帧率转换和双输入离线拼接。拼接逐包核对 H.264 与 AAC 的内容、顺序和时间戳。iPad 模拟器验证有色补边、原画面像素、组合滤镜及音画时间戳。 [FFmpeg 接入](ffmpeg-ios.md) |
| 路径、IO、错误、超时及取消 | `native/root/`、`engine/runtime/` | 共享运行时的执行和文件边界 | 并发执行两条命令，验证 stdout 与 stderr 分离、保留退出码、分别取消、路径越界拒绝、启动失败与超时；切换 App 或工作区后不会串用环境变量和 API Key。 |

Fish Pocket 锁定的运行时版本为 DSH `0.2.2-rc.5`、digidem/nodejs-mobile `24.20.0-0`、just-bash `3.6.2`、pnpm `11.28.5`、CPython `3.15.2`、libgit2 `1.9.7`、FFmpeg `9.0.2`。 [Fish Pocket 第三方组件与限制](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/THIRD_PARTY_NOTICES.md)

### 模型、技能、插件和连接器

| 能力 | Fish Pocket 代码或记录 | 接入位置和依赖 | 本项目验收条件 |
| --- | --- | --- | --- |
| DeepSeek、自定义 API Key、OpenAI/Anthropic/Gemini 兼容接口 | `docs/webui/settings-plugins.md`、1.2.2 模型切换 | DSH 模型配置，宿主凭据库和用户配置的 HTTPS 服务 | 每种 API 协议分别记录文本流和工具调用，测试无效 key、撤销、被截断的流与切换模型。凭据按宿主隔离并从日志和导出中去除。 |
| 宿主模型服务与 EtherGate | 通用宿主接入 | 宿主注入当前账号模型配置，可用自身中继。EtherGate 路由校验官方端点 | 使用宿主账号发起真实流式请求，验证失效账号、切换渠道及退出后的状态。 |
| 技能、MCP | `engine/skills/`、`docs/webui/settings-plugins.md` | 官方 DSH 技能目录、宿主批准的 HTTPS MCP 与随包 stdio MCP | 覆盖技能安装、调用、审批、升级和禁用。预审随包程序通过 Node Worker 和上游 stdio 协议接入官方 ACP，工作区外部程序执行另需适配。 [用户技能](skill-packages.md) · [随包 stdio MCP](bundled-mcp-stdio-ios.md) |
| 连接器、Bot 共享授权 | `engine/plugins/ios-connectors/`、1.2.0 | `DSHOAuthConnector`、宿主账号凭据及 HTTPS MCP | 本机 TLS 夹具已验证 PKCE 换令牌，经审批调用工具，撤销后旧令牌失效。真实提供方授权界面、自动发现、动态注册和 Bot 共用授权待验收。 [OAuth 连接器](oauth-connectors.md) |
| 连接器品牌图标 | `THIRD_PARTY_NOTICES.md` | `DSHConnectorIcons` 与 Simple Icons 16.37.0 | iPhone 模拟器从实际 App 资源包读取 GitHub、Google Drive、Linear、Notion 四个矢量图标。 [品牌图标](connector-icons.md) |
| 工作区生成、图片编辑和图库 | `dsh-image-gen 0.11.4` | `DSHImageGenerator`、`DSHImageEditor`、`DSHImageGalleryView` 与宿主固定的 HTTPS 服务 | 支持双重审批、确认快照上传、PNG/JPEG 工作区写入、重定向和超限响应拦截。图库支持导入、预览、导出、移出、收藏和格式筛选。iPhone 模拟器验证离线旋转、翻转、裁剪及另存副本，并逐像素核对 PNG。蒙版画布实测绘制、擦除、逐笔撤销重做、重置和应用。图片服务实测本机 HTTPS。 [工作区生图](native-image-generation.md) · [编辑](native-image-editing.md) · [图库](image-gallery-ios.md) |
| 插件目录、安装、启用、升级、卸载 | `app/DshIOS/Models/PluginStoreCatalog.swift`、`engine/ios.patch.yml`、1.0.1、1.1.0 | 随包插件、签名技能包、数据依赖和签名 QuickJS 目录 | 完整 App 实测目录验签、源码审阅、安装、启用、同会话升级、回滚拦截、年龄变更后的权限撤销和卸载。生产发布域及公开运营待部署。 [在线技能目录](skill-catalog.md) · [端内包管理](device-skill-package-manager.md) · [签名 JavaScript 目录](quickjs-plugin-catalog-ios.md) |
| 插件创建 | 1.2.1 创造模式 | Swift 技能包和完整验证 App 的 QuickJS 编辑面板 | 数据型技能包可创建和导出。iPhone 在验证 App 编写脚本、查看源码与 SHA-256，并在同一 DSH 会话内验证新版本和停用。旧审批无法运行替换后的注册。 [技能包](skill-packages.md) · [QuickJS 本地插件](quickjs-ios.md) |

Fish Pocket 的锁定 README 描述了默认目录入口可配第三方索引和纯 JS npm 插件，1.0.1 版本历史使用「插件市场」名称。其设备能力设计也指出同一 Node 环境内的第三方插件可能触达原生绑定。把这一行为计入本项目的隔离和发行验收。 [锁定版 README](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/README.en.md) · [设置及插件](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/docs/webui/settings-plugins.md) · [本机服务](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/docs/native-services.md)

### 手机能力和系统入口

| 能力 | Fish Pocket 代码或记录 | 接入位置和依赖 | 本项目验收条件 |
| --- | --- | --- | --- |
| 日历与提醒事项 | `native/ios-native/caps_calendar.m`、`caps_reminders.m`、1.2.0 | EventKit，iOS 17 日历区分仅写与完整访问 | iPhone 模拟器通过日历创建、更新和删除，提醒事项创建、更新、完成和删除，以及撤销后的拦截。完整授权档位的签名真机验收待测。 [原生动作验收](native-actions.md) |
| 闹钟 | `native/ios-native/caps_alarm.m`、1.2.0 | iOS/iPadOS 26 起需要 AlarmKit 和宿主用途描述。旧系统可单独提供获准的本地通知。 | 通用验证 App 提供工作区闹钟管理和 DSH 审批工具。iPhone 与 iPad 模拟器验证未授权拦截、系统授权、一次性及每周多个重复日、冷启动及取消，iPad 另通过跨工作区拒绝与核对标题。真机响铃、锁屏及系统设置撤销待验收。 [闹钟](native-alarms-ios.md) |
| 联系人和照片 | `native/ios-native/caps_contacts.m`、`caps_photos.m`、1.2.0 | Contacts、系统照片选择器、PhotoKit 仅添加及相簿权限 | iPhone 模拟器验联系人授权与撤销、选定照片读取和仅添加模式的 PNG 写入。iPad 模拟器实测授权和撤销、普通相簿读写及成员调整。通用 App 通过正常会话连接和断开相簿，并执行两级审批。照片工具也支持收藏、隐藏和按系统确认删除选定照片。 [系统照片](native-photos.md) |
| 文件授权 | `native/ios-native/caps_files.m` | `DSHWorkspaceFilesView`、系统 Files 选择器和安全作用域文件复制 | 通用 App 提供工作区文件入口。iPad 独立宿主实测取消、跨 App 多选、向选定子目录导出、逐字节比对和同名保护。iCloud、第三方提供器及签名真机待验收。 [Files 接入](workspace-files-ios.md) |
| HealthKit 只读 | `native/ios-native/caps_health.m`、1.2.0 | 宿主 entitlement、描述和受支持设备，按数据类型申请读权限 | 用测试健康样本验证读路径，撤销后确认无样本返回。HealthKit 会隐藏读授权状态，禁止根据空结果断言已拒绝。 |
| 位置和地图 | `native/ios-native/caps_location.m`、`caps_maps.m` | Core Location、MapKit；由宿主明确指定查询区域和路线端点 | iPhone 模拟器已验位置授权与撤销、限定范围搜索及 Apple 地图路线交接。地图接口用宿主给定坐标。 [地图接入](native-maps.md) |
| OCR 与语音 | `native/ios-native/caps_vision.m`、`caps_transcribe.m`、`app/DshIOS/Call/`、1.2.2 | Vision、Speech、`NativeSpeechPlayer`、AEC3 与宿主音频会话 | 验证 App 支持端内转写、回复朗读、前台边听边播，以及单独录制、试听并保存会话语音附件。签名设备待验真实采音、扬声器和来电中断。 [本机语音](native-voice-conversation.md) · [回声消除](aec3-ios.md) · [语音附件](voice-notes-ios.md) |
| 内置浏览器 | `app/DshIOS/Browser/`、1.2.1 | 受限 WKWebView、来源白名单、`DSHBrowserTools`、Page Agent 和原生反馈层 | 支持读取、语义提纲、主文档和指定区域双轴滚动、填写、点击、选择单选下拉项、同源表单与链接下载。iPhone、iPad 模拟器通过双轴滚动、审批期间选项或指定区域被替换时的拦截及原生反馈。下载可使用临时网页登录状态。iOS 18.4 起可由用户选择文件并交给同源表单。 [原生动作](native-actions.md) · [DSH 浏览器工具](browser-tools.md) |
| 剪贴板 | `docs/native-services.md` | SwiftUI 系统粘贴按钮与 UIKit 本机剪贴板 | 由用户点按粘贴或复制。iPhone 模拟器实测纯文本的字节限制和临时剪贴板 Unicode 写入。系统粘贴按钮交互和物理设备 Handoff 待验收。 [剪贴板](native-clipboard.md) |
| 邮件和短信撰写 | `docs/native-services.md` | `NativeMessageComposer` 和系统 MessageUI 编辑器 | iPhone 模拟器实测草稿字段与可用性，已通过无签名设备目标构建。签名设备上配置账户后的用户编辑和发送待验收。 [草稿接入](native-message-composer.md) |
| 分享扩展 | `app/ShareExtension/`、`app/Shared/ShareInbox.swift`、1.2.1 | `DSHShareCapture`、`DSHShareInbox`，完整验证 App 内嵌扩展 | iPhone 模拟器经系统面板验证取消、保存、编辑并投递到普通会话、Bot 私聊或指定群组成员。分享文件复制到工作区后通过原始字节比对。 [分享](share-inbox.md) |
| App Intents、Siri、快捷指令 | `app/DshIOS/AppShortcuts.swift`、`app/Shared/*Intent.swift`、1.1.0、1.2.2 | 各宿主自身动作、深链和设备解锁状态 | iPhone 17e 在系统快捷指令中按名称冷启动并呈现离线 Mini App。iPad Pro 从系统快捷指令打开指定 Bot 的实际 DSH 私聊，宿主回归另查同名结果按 ID 区分、冷启动和其他工作区拦截。Siri 语音和签名真机待验收。 [Mini App 验收](mini-app-shortcuts-ios.md) · [Bot 验收](app-intents.md) |
| 控制中心及小组件 | `app/LiveActivity/`、`app/Shared/WidgetSnapshot.swift`、1.1.0 | WidgetKit、进度快照、宿主 App Group 和路由 | 通用 App 的嵌入式 DSH 实测发布运行中、待审批、完成和中断。iPhone 17e 在系统控制中心与主屏幕添加入口，分别点按并冷启动到原会话及已保存回复。真机刷新时序与锁屏认证待验收。 [会话进度](session-progress.md) |
| 实时活动和灵动岛 | `app/DshIOS/LiveActivityController.swift`、`app/LiveActivity/`、1.2.0 | ActivityKit、本机进度快照和会话路由 | iPhone 模拟器已验证实际启动、审批状态更新、结束，以及活跃和冷启动的系统会话链接。锁屏和灵动岛视觉效果、后台更新及远程 APNs 仍待验收。 [会话进度](session-progress.md) |
| Apple Watch | `app/Watch/`、`app/DshIOS/WatchLink.swift`、1.2.0 | `DSHWatchSupport` 的 iPhone 中继、watchOS 客户端和通用 Watch 构建配置 | 通用 Watch 配置已嵌入配套 App，iPhone 可按需同步当前进度并单独转交普通 DSH 工具审批。完整模拟器包核对了两端二进制及配套标识。iPhone 17e 的通用 App 实测启用前关闭、启用后提示配对及冷启动复原。协议测试覆盖会话绑定、过期和一次性处理。配对后的实机收发待验收。 [Watch 接入与验收](watch-relay.md) |
| iPad 多窗口 | README 录屏、`app/DshIOS/DshIOSApp.swift` | SwiftUI `WindowGroup`、共享运行时、按场景路由 | iPad 模拟器验证两个系统场景共用一个引擎，各自流式回复、审批和读取对应会话历史。一窗允许，另一窗拒绝。系统强制丢弃后的重开待验收。 [示例](ipad-multiwindow.md) |
| iCTRL 跨 App 控制 | `app/DshIOS/PhoneControl/`、1.2.1 | 可选的 XCUITest 伴随运行器。参考配置需要开发者模式、签名侧载、设备配对及本机服务 | 已核对 iCTRL 公开协议中的设备确认与停止能力。实际跨 App 控制、录制和回放待使用签名配对设备验收。 [iCTRL 接入条件](https://github.com/OpenMinis/iCTRL/blob/main/README.md) |
| 后台暂停、超时和回前台 | `BackgroundKeeper.swift`、`Models/BackgroundWork.swift` | 宿主生命周期、iOS 后台 API、可恢复会话，远程会话由中继端执行 | 调度器已验收在原工作区重新打开后补投一次。系统锁屏冻结、任务到期和后台启动仍待设备验证。 [会话调度](schedule.md) |

参考中还列出音乐、天气和智能家居。扩展对齐时分别验证公开框架、entitlement、账号启用条件和拒绝路径。Fish Pocket 配置展示了 AlarmKit 在旧系统上的弱链接，并说明 iCTRL 运行器属于独立第三方应用。 [本机服务](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/docs/native-services.md) · [入口和设备要求](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/README.en.md#phone-control) · [iCTRL 锁定参考](https://github.com/OpenMinis/iCTRL/tree/bd053710b614963fe9dfd50862b596ec791bc7f6)

### Mini Apps、Bot 和远程会话

本机已实现离线 Mini App 包生命周期和发布者签名的在线目录。目录安装结果按发布者和账号保存，隔离 WebKit 和路由在 iPad 验证。验证 App 为本机工作室提供 WidgetKit 主屏幕入口。远程 DSH 通过自建 HTTPS 伴随服务配对接入。本机 Bot 还可以使用经批准的 Telegram 聊天和话题。 [Mini App 接入](host-integration.md#mini-apps) · [在线目录](mini-app-catalog-ios.md) · [主屏幕入口](mini-app-home-widget.md) · [远程伴随服务](remote-companion.md) · [Telegram](telegram-bot-ios.md)

| 能力 | Fish Pocket 代码或记录 | 接入位置和依赖 | 本项目验收条件 |
| --- | --- | --- | --- |
| Mini App 生成与安装 | `app/DshIOS/MiniApps/`、`engine/skills/mini-apps/`、1.2.1 | 静态资源包和可选 Sucrase、React 编译资源；宿主负责校验、运行和发布元数据 | iPad 已实测端内编译 JSX、TSX 和 TypeScript、本地 React 交互和调度。编译失败保留已安装版本；包外导入和页面网络请求被拒绝。 [React 接入](mini-app-react.md) |
| 在线 Mini App 目录 | `app/Shared/MiniAppCatalog.swift` | 发布者固定公钥、Ed25519 目录、归档摘要、通用链接和账号隔离 | iPad 回环夹具实际安装和升级并渲染页面，核验版本回退、年龄门槛、账号切换、篡改和重定向拒绝。与生产发布域的通用链接交接待验收。 [在线目录](mini-app-catalog-ios.md) |
| Mini App 隔离、更新、删除和入口 | `app/DshIOS/MiniApps/`、`app/Shared/MiniAppCatalog.swift`、1.2.1–1.2.2 | 独立 WebKit 存储与桥权限、App Intents 和 WidgetKit | iPhone 17e 实测从系统目录放置主屏幕小组件，配置时选择指定 Mini App，点按后冷启动并渲染匹配的离线页面，最后移除测试组件。宿主链接的热启动、更新和旧入口拒绝也已验证。后台刷新时序及签名设备待验收。 [小组件验证](mini-app-home-widget.md) |
| 会话调度 | `engine/package.json`、1.2.0 | 官方 DSH Scheduler 和每账号、工作区的原子 JSON 后端 | iPad 实测定时投递和回执，本机测试覆盖启动时处理错过的投递、工作区隔离和冲突编辑。精确后台投递需要持续运行的环境。 [会话调度](schedule.md) |
| Bot 单聊与群组 | `engine/package.json` 的 `ds-bot`、1.2.0 | `DSHBots` 独立会话、共享上下文和 Telegram 聊天绑定 | 运行时验证成员隔离、工具审批、停止及重新进入后的恢复。Telegram 本地夹具验证聊天、话题和发送者隔离，官方 DSH 的同轮回复，显式出站确认与失败后的待办恢复。真实平台验收需实际 Bot。 [本机 Bot](local-bots.md) · [顺序群聊](ordered-bot-round-ios.md) · [Telegram](telegram-bot-ios.md) |
| 配对、控制 DSH/Codex/Claude Code | `app/DshIOS/Remote/`、`docs/remote-control.md`、1.2.0 | `DSHRemoteCompanion` 和自建 HTTPS 伴随服务，允许部署者配置标准 ACP stdio 适配器 | 官方 DSH 已验 TLS 配对、流式回复、批准、打断、重连及撤销。等待审批时断线可恢复原会话，旧批准被拒并使用新审批。真实 Claude Code 适配器已验创建会话、切换 Plan 和关闭。真实 Codex 适配器已验握手及未登录时的会话拒绝。两者使用账号的模型对话待验收。 [远程验收](remote-companion.md) |
| 本机和远程会话入口 | `docs/remote-control.md` | 宿主会话列表、进度事件、通知和 App 恢复；远端 APNs 需服务支持 | 远端继续运行时暂停本地 App，回前台增量同步；确认本机会话仍可在没有伴随电脑时完成。 |

DS Bot 锁定参考版本为 `0.4.7`（Apache-2.0）。Fish Pocket 的远程文档明确机器或服务器必须在线，手机暂停后的实时更新取决于后台连接或另行提供推送。 [DS Bot](https://github.com/Fei2411/DS-Bot) · [Agents Anywhere](https://github.com/anywhere-labs/Agents-Anywhere) · [Fish Pocket 远程控制](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/docs/remote-control.md)

## Apple 规则与验收条件

规则已于 2026 年 12 月 13 日通过 Apple 官网页面复核。提交时需要根据实际功能和发行形态重新核对。

| 条款 | 对该运行时的约束和验证 |
| --- | --- |
| 2.5.1 公共 API，2.5.2 自包含与下载代码 | 构建产物使用签名嵌入的引擎和原生库，并以实际工作区授权范围读写。验证下载和执行路径，识别会新增/修改宿主或其他 App 功能的下载代码，同时核对适用的 4.7 范围。开发签名的 iCTRL XCTest 运行器与宿主商店产物分别验收。 |
| 2.5.4 后台服务 | 对照 `beginBackgroundTask` 到期回调和受支持的 BackgroundTasks 策略，测试系统挂起、超时和重入。音频后台模式仅用于实际音频用途，持续调度依赖相应的受支持执行条件。 |
| 2.5.6 网页浏览、2.5.8 主屏幕、2.5.11 Siri/快捷指令、4.4 扩展 | 网页入口走适当的 WebKit 机制，按平台提供的方式打开 Mini App，核对 Intent 可由本宿主完成和扩展可独立验收。 |
| 4.7.1 软件目录与内容管理 | 对实际提供的 Mini Apps、chatbot 和插件审核隐私、内容过滤、举报响应、拉黑机制和数字购买规则。 |
| 4.7.2 原生 API，4.7.3 逐个软件实例许可 | 适用 4.7 的软件若接触原生 API 或平台技术，需事先取得 Apple 许可。向该软件共享数据和隐私权限前逐项获得用户明确同意。在隔离样本中验证无法继承宿主的系统授权。 |
| 4.7.4 索引和通用链接，4.7.5 年龄限制 | 若发布适用 4.7 的目录，提供完整软件索引与元数据、每个条目的通用链接，并标识超过宿主分级的内容、验证或读取申报年龄并实施限制。 |
| 5.1.1–5.1.3、5.1.5 隐私、第三方 AI、健康与位置 | 宿主说明用途、数据保留及撤销方式。明确将何种个人数据发送给哪家第三方 AI，并在发送前取得明确许可。验证位置与健康数据的实际访问范围和去向，按健康特定规范限制用途及存储。 |

[软件要求与后台](https://developer.apple.com/app-store/review/guidelines/#software-requirements) · [Mini Apps 和插件](https://developer.apple.com/app-store/review/guidelines/#third-party-software) · [隐私](https://developer.apple.com/app-store/review/guidelines/#privacy) · [BackgroundTasks](https://developer.apple.com/documentation/backgroundtasks) · [HealthKit 授权](https://developer.apple.com/documentation/healthkit/authorizing-access-to-health-data)
