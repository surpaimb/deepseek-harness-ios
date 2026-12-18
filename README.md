# dsh-ios-runtime 0.2.0

[English quickstart](docs/ios-quickstart-en.md) · [中文接入指南](docs/ios-integration.md) · [Source verification / 源码核对](docs/verification.md) · [Third-party notices](THIRD_PARTY_NOTICES.md)

**Historical source snapshot.** The SDK embeds DeepSeek Harness 0.2.2-rc.5. The Swift runtime, engine, tests, build scripts and lockfiles come from the 0.2.0 release. The original npm artifact is unchanged. Its precompiled NodeMobile slices contain build-machine paths. This tag excludes binaries, local records and host-specific integrations. Review the [build notes](docs/node-ios.md) before redistributing a build.

**历史版本源码**。本标签保留 SDK 0.2.0 的运行时、引擎、测试、构建脚本及依赖锁。已移除产品专用示例、内部资料和旧提交历史。原 npm 包的两个 NodeMobile 切片带有构建机路径。公开源码不含这些二进制，发布新构建前请隔离构建环境并复核路径。

根目录 Swift 包提供源码模块。包含内嵌引擎的 `DSHLocalRuntime` 通过下方 npm 包或本地构建的 SDK 接入。

`dsh-ios-runtime` 是可嵌入 iPhone 和 iPad App 的 DeepSeek Harness 运行时。DSH 在 App 进程内运行，处理会话、工作区和经批准的工具调用。宿主通过 Swift 和 Agent Client Protocol（ACP）提供界面、账号与审批，模型推理由宿主配置的服务处理。

## 使用 npm SDK

在宿主项目目录安装公开发布的版本。

```sh
npm install --save-exact dsh-ios-runtime@0.2.0
```

在 Xcode 添加本地 Swift Package `node_modules/dsh-ios-runtime/SDK`，把 `DSHLocalRuntime` 链接到 App target。该包的 iOS 部署目标最低为 15，提供 iPhone 和 iPad 真机的 arm64 切片，以及 Apple Silicon 模拟器的 arm64 切片。 [npm 版本页](https://www.npmjs.com/package/dsh-ios-runtime/v/0.2.0) · [iOS 接入指南](docs/ios-integration.md) · [English quickstart](docs/ios-quickstart-en.md)

接入时先用 `realpath` 规范化 ACP 会话的工作区路径。 [发布包接入与验收](docs/runtime-distribution-ios.md)

## 构建输入

| 组件 | 版本和许可 |
| --- | --- |
| DeepSeek Harness | 官方 `dsh-v0.2.2-rc.5`，提交 `9c2670d3bce5275e0d1610272958121af87787bb`，MIT。 [上游](https://github.com/deepseek-ai/deepseek-harness/tree/9c2670d3bce5275e0d1610272958121af87787bb) · [许可副本](docs/licenses/DeepSeek-Harness.txt) |
| Node.js | 精确 `24.23.0`。iOS 构建以 Digidem 移植配方 `5225fdc462fbe14abba6b6dcfbd3399086297c8b` 为基线重建。Node 与移植补丁采用 MIT，附带组件许可随 Node LICENSE 提供。 [源码校验和与构建记录](docs/node-ios.md) |
| 命令适配 | `just-bash@3.6.2`，Apache-2.0。为官方 Bash 工具提供进程内、工作区受限的执行环境。旧宿主仍可调用单命令终端接口。 |
| JS 依赖 | 版本、下载完整性和发布许可见 [package-lock.json](engine/package-lock.json)。Apple 构建保留已安装依赖随包提供的许可文件和上面两项许可。 |
| Fish Pocket | 参考源码提交 `c93916505efea46cbdc42fb6a85acab30a2141f9`，App Store `1.2.2`。本项目基于官方 DSH 和独立编写的适配层。 [参考版本与授权说明](docs/capability-matrix.md) |

20 项主要组件的实际版本、接入位置和待补能力见 [组件核对表](docs/capability-matrix.md#主要组件接入核对)。

## 本机验证

从仓库根目录执行以下步骤。使用 Node.js 24.23.0 和同一安装中的 npm。在 Apple Silicon Mac 上运行：

```sh
node --version
npm --prefix engine ci --omit=optional --ignore-scripts --no-audit --no-fund
node --test engine/test/*.test.mjs
swift build
```

测试用合成端点执行官方 DSH 消息协议和实际工具生命周期。模型路由夹具覆盖 Anthropic Messages、OpenAI Chat Completions 和 Gemini。真实账号验收单独记录。

Windows 的官方文件编辑工具通过平台可选包保留文件访问控制列表。iOS 打包步骤省略桌面可选二进制。

## 构建 iPhone 和 iPad 验证宿主

需要 Apple Silicon Mac、完整 Xcode 和 iOS SDK、Python 3.12、Node 24.23.0、XcodeGen 2.49.1 或更新版。Swift 包最低 iOS 15，验证宿主最低 iOS 17。

```sh
bash scripts/build-node-ios.sh --build
bash scripts/prepare-example-ios.sh
xcodebuild -scmProvider system -onlyUsePackageVersionsFromResolvedFile \
  -project Examples/VerificationApp/DSHVerification.xcodeproj \
  -scheme DSHVerification -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .artifacts/verification-simulator ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  CODE_SIGNING_ALLOWED=NO build
xcodebuild -scmProvider system -onlyUsePackageVersionsFromResolvedFile \
  -project Examples/VerificationApp/DSHVerification.xcodeproj \
  -scheme DSHVerification -destination 'generic/platform=iOS' \
  -derivedDataPath .artifacts/verification-device CODE_SIGNING_ALLOWED=NO build
```

如果已运行过源码预检，可用 `DSH_NODE_IOS_WORK="$PWD/.artifacts/ios-build"` 指定新的构建目录，并通过 `DSH_NODE_IOS_CACHE` 复用预检已校验的源码归档。脚本生成 iOS 设备与模拟器的 arm64 XCFramework、App bundle 内的 Engine 文件夹和本地 Xcode 工程。只需要模拟器切片时使用 `--build-simulator`，然后构建模拟器目标。

`prepare-example-ios.sh` 默认生成完整验证 App。它连接 SwiftTerm、SwiftMath、CPython、FFmpeg、静态 libgit2、AEC3 和 QuickJS。工具入口包括离线 pnpm 和 pip、官方 Headless 单次任务、HTTPS Git、DS Bot 群组、随包插件、本机 JavaScript 插件、小应用工作室和端内语音。构建复用本机源码、Swift 包与 XCFramework 缓存，缺少的组件按固定版本准备。使用 `--lean` 生成核心配置时，可以省略命令中的 `-onlyUsePackageVersionsFromResolvedFile`。 [组件版本和运行范围](docs/capability-matrix.md#主要组件接入核对) · [设备与服务验收](docs/verification.md)

选中一台可用模拟器后执行下列命令。真机使用能签署当前 Bundle ID 的团队和开发配置，在 Xcode 中为 App 与内嵌框架签名并运行。

```sh
xcrun simctl list devices available
xcrun simctl install booted .artifacts/verification-simulator/Build/Products/Debug-iphonesimulator/DSHVerification.app
xcrun simctl launch booted dev.dshruntime.verification
```

验证 Apple「快捷指令」时，运行 `scripts/smoke-mini-app-shortcuts-ios.sh <simulator-UDID> <Debug-DSHVerification.app> --sign-simulator-clone`。脚本对独立副本中的扩展和宿主做模拟器包签名，并验证系统点按已命名的 Mini App。 [快捷指令复测](docs/mini-app-shortcuts-ios.md) · [Apple 包资源签名说明](https://developer.apple.com/documentation/technotes/tn3126-inside-code-signing-hashes)

用 Debug 构建自动测试本机 Swift 流式文本、ACP 工具审批、会话重开以及审批中的强制退出与恢复。脚本安装验证宿主并启动合成模型，JSON 报告保存在 `.artifacts/simulator-smoke/`。独立的联系人权限测试会在同一个模拟器上验证授权重置、允许及撤销。

```sh
bash scripts/smoke-example-ios.sh <simulator-UDID>
bash scripts/smoke-native-permissions-ios.sh <simulator-UDID>
```

使用 `prepare-example-ios.sh --device-core` 可构建使用普通开发描述文件的核心设备包。用匹配设备的开发描述文件签名后，可运行两阶段真机诊断，核对 Node、工具审批、工作区边界和重启恢复。 [签名真机验收](docs/device-runtime-smoke.md)

1. 配置模型并创建会话。默认是 `deepseek-official` 的 `deepseek-flash`。使用专门的模型账号或本机夹具。观察答复由多个增量组成。
2. 请模型读取 `welcome.txt`，拒绝并检查结果，再批准一次。请模型调用 `host_workspace_file_count`，批准后检查 Swift 工具返回。执行 `/plan` 后让模型提交计划，检查单独的计划确认卡。
3. 在待审批时打断，重新发起该操作。请求期间切到后台，再返回前台检查可见状态。断开事件流后从历史恢复，并检查重复的工具执行是否被丢弃。
4. 在完成后以及等待审批时分别强制终止 App；重新启动、恢复同一个会话，检查历史和中断标记，继续发送一条消息。
5. 在实际启用权限的宿主中，用合成日历、提醒或联系人数据实测授权、撤销和恢复。检查两个宿主各自的容器、Keychain 服务和连接内模型身份。

模拟器可在 Mac 运行 `node Examples/VerificationApp/mock-model.mjs`，在 App 使用默认服务和模型，输入地址 `http://127.0.0.1:41727` 与夹具密钥 `dsh-simulator-fixture`。该夹具提供流式文本、读文件和 Swift 文件计数两种工具。计划审核可使用真实模型或引擎自动化夹具。真机的 `127.0.0.1` 指向设备本身，请使用实际配置的 HTTPS 模型服务。

## 源码接入与可选组件

- 下列接口来自仓库的共享运行时和验证宿主。直接集成发布包的开发者从 `DSHLocalRuntime` 和 ACP 开始，并按需查看可选组件的构建条件。 [iOS 接入指南](docs/ios-integration.md)
- 添加本仓库的 Swift Package 以及构建出的 `NodeMobile.xcframework`。使用验证宿主同样的 C 声明和启动接口，把已打包的 Engine 放入 App bundle。让同一进程的各窗口共享 `DSHEmbeddedRuntime`。
- 调用 `start`、`initialize`、`events`、`createSession`、`prompt`、`approve`。冷启动恢复用 `resume` 和 `session/history`。同一引擎的事件重连仍使用原会话，从历史分页补齐后继续消费增量。
- `DSHWorkspace` 提供宿主级工作区读写及 Files 单文件导入导出。根会话可以用 `exportSession` 和 `importSession` 迁移，DeepSeek 网页聊天导出使用 `importDeepSeekHistory`。宿主终端用 `terminal/run`、`terminal/cancel` 处理标准输入、输出、退出码、超时与取消。 [DeepSeek 导入](docs/deepseek-history-import.md) · [Bash 与 Git](docs/execution.md)
- `DSHClient` 提供已关闭会话的工作区回收站、原 ID 恢复和经确认的有限永久删除。 [会话回收站](docs/session-trash.md)
- 宿主终端与经审批的 Bash 可运行随 App 发布的 Node 程序。构建机可用已锁定的 pnpm store 离线打包引擎。 [Node 程序与 pnpm](docs/node-programs.md)
- `DSHImageAttachment` 提供选定图片的 Swift 转码、ACP 图片输入和会话内持久化。官方 `read_image` 经审批读取工作区图片。`pendingInput`、`steer` 和 `updateQueuedInput` 提供运行中的插话与排队编辑。 [图片与追加输入](docs/conversation-input.md)
- 自定义模型使用 `openai-compatible`、`anthropic-compatible` 或 `gemini-compatible`。EtherGate 路由为 `ethergate`，端点固定为 `https://ethergate.cn/v1`，账号和模型由宿主配置。
- 原生工具以 `DSHHostTool` 注册，收到 DSH 工具审批后再通过已订阅事件执行。由 Swift 宿主校验参数和当前授权。`NativeCapabilities` 提供日历、未完成提醒、联系人、OCR、选定照片、本机音频转写和单次定位接口。
- 账号可切换的宿主使用 `activateScope` 和 `closeScope`。同一 Node 线程可以依次为不同账号打开私有会话，关闭账号作用域后旧客户端的访问令牌失效。
- `bundledPlugins`、`changeBundledPlugin` 和 `listSkills` 提供随 App 发布的插件目录、安装、启用、升级及卸载。验证 App 随包提供原版回收站列表和原版 Image Studio 离线规格。示例 `workspace-overview` 提供官方技能加载和可审批的工作区统计。 [插件构建](docs/reviewed-plugins-ios.md) · [图片模型规格](docs/reviewed-image-studio-ios.md)
- `DSHSkillPackage` 安装用户选定的 `SKILL.md` 和文本资源。`DSHRemoteCompanion` 可配对自建 HTTPS 服务，并用同一个 ACP 类型接入远程会话。 [用户技能](docs/skill-packages.md) · [远程伴随服务](docs/remote-companion.md)
- `DSHSkillCatalogSource` 支持可信发布者的签名目录、缓存、下载验校和技能安装升级。`DSHClient` 可创建、暂停、修改和运行官方 DSH 会话调度任务。 [在线技能目录](docs/skill-catalog.md) · [会话调度](docs/schedule.md)
- 验证 App 的端内包管理可以预览签名技能包的精确版本和依赖，确认后安装或升级，也可用 Files 转移已签名的包集合。 [端内包管理](docs/device-skill-package-manager.md)
- `DSHBots` 提供本机 Bot 私聊、显式选择成员的群组协作和可恢复的群组轮次。 [本机 Bot](docs/local-bots.md)
- `DSHOAuthConnector` 支持 OAuth PKCE、账号凭据隔离和经审批的 HTTPS MCP 工具。可选 CPython、QuickJS 和 FFmpeg 适配器提供可信 Python 模块、隔离的所选 JavaScript 文件及媒体处理。 [OAuth 连接器](docs/oauth-connectors.md) · [本机 CPython](docs/cpython-ios-proof.md) · [本机 JavaScript](docs/quickjs-ios.md) · [FFmpeg](docs/ffmpeg-ios.md)
- iOS 宿主可接入授权日历与提醒事项操作、受限 WebKit 导航及经确认的网页填入和点击、系统文本粘贴和复制、原生朗读、分享收件箱、WidgetKit 会话快照和 ActivityKit 进度。 [原生操作](docs/native-actions.md) · [剪贴板](docs/native-clipboard.md) · [朗读](docs/native-speech-player.md) · [分享](docs/share-inbox.md) · [小组件与实时活动](docs/session-progress.md)
- `DSHBrowserTools` 将经过宿主确认的网页读取和控件操作作为 DSH 工具。浏览器可在网页上方显示原生状态、控件高亮和指针。`DSHConnectorIcons` 提供随包连接器品牌矢量图标。 [浏览器工具](docs/browser-tools.md) · [连接器图标](docs/connector-icons.md)
- `NativeCapabilities` 支持仅添加权限的系统图库写入。`DSHWatchSupport` 提供手表进度、一次性审批与 iPhone 回执。 [图库保存](docs/native-photos.md) · [Apple Watch](docs/watch-relay.md)
- `NativeCapabilities` 提供限定区域的 Apple 地图搜索与所选路线交接。`NativeMessageComposer` 提供系统邮件和短信草稿。分享扩展中的文字与链接可在宿主生成会话或 Bot 草稿。 [地图](docs/native-maps.md) · [邮件与短信](docs/native-message-composer.md) · [分享草稿](docs/share-inbox.md#会话和-bot-草稿)
- iPad 多窗口示例在同一进程内共用一个引擎，按各自的会话路由接收流式输出和工具审批。 [iPad 接入](docs/ipad-multiwindow.md)
- 模型生成或用户选取的本地 Mini App 包由 `DSHMiniAppStore` 校验和安装，`DSHMiniAppViewer` 在临时 WebKit 环境里打开本地资源。 [Mini App 接入](docs/host-integration.md#mini-apps)
- 可选 `DSHMath` 使用随包 KaTeX 排版回复公式。宿主可用 Sucrase 和随包 React 在 iOS 上编译本地 Mini App。可选 AEC3 接收宿主提供的播放与采集 PCM，在本机完成回声处理。 [公式](docs/math-rendering.md) · [React Mini App](docs/mini-app-react.md) · [AEC3](docs/aec3-ios.md)
- 可选 SwiftTerm 视图显示现有工作区终端的输出。可选 SwiftMath 对单个公式做原生排版，并可退回离线 KaTeX。工作区图片支持经确认的 HTTPS 生成与编辑，在原生图库中浏览、导入和导出。 [终端视图](docs/swiftterm-ios.md) · [原生公式](docs/native-math-ios.md) · [工作区生图](docs/native-image-generation.md) · [编辑图片](docs/native-image-editing.md) · [图库](docs/image-gallery-ios.md)
- 验证宿主提供打开对话和打开已安装 Mini App 的 App Intents。产品可用各自的路由、界面和快捷指令名称连接同一运行时。 [App Intents 示例](docs/app-intents.md)
- [Capacitor 8 示例](Examples/Capacitor/README.md) · [宿主接入与签名](docs/host-integration.md) · [逐项功能与 Apple 审核依据](docs/capability-matrix.md)

[源码核对与测试](docs/verification.md)

## 许可协议

本项目自有代码和文档采用 MIT 许可，版权署名为 `surpaimb`，允许商用集成、修改和再分发。分发时应保留版权和许可声明。随包的 DeepSeek Harness、NodeMobile 和其他第三方组件适用各自的许可条款。 [MIT 许可全文](LICENSE) · [组件与许可记录](docs/capability-matrix.md#主要组件接入核对)
