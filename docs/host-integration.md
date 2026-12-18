# 宿主接入与构建环境

从[快速接入](ios-quickstart-zh.md)开始。Swift App 链接 `DSHLocalRuntime`。使用 WebView 时，由原生层持有运行时并向前端转发 ACP 事件。宿主负责账号、权限、模型、凭据、签名和界面。运行时无需任何特定产品的源码、账号服务或中继。

## 构建与账号边界

- 使用 Apple Silicon Mac、Xcode 和 iOS 模拟器。签名设备需要宿主自己的开发团队、Bundle ID 和描述文件。提交诊断前移除设备标识、签名详情及本机绝对路径。
- 将账号与工作区映射为稳定的不透明标识。原生层从凭据存储读取模型配置，仅向 WebView 发送渲染和操作所需的字段。
- 在切换账号之前取消未决审批、关闭旧订阅并等待 `runtime.close()`。按账号、会话和事件顺序路由消息，丢弃来自旧作用域的回调。
- 一个产品可同时支持本机运行和远程连接。配对、断线重连和远端授权由各自的传输层实现，明确标注每个操作实际在哪一端执行。

[Capacitor 8 示例](../Examples/Capacitor/README.md) · [已有 ACP 客户端接线](acp-client-ios.md) · [源码构建与签名](developing-ios.md)

## 运行时提供的本机服务

### 私有工作区及 Files

`DSHWorkspace(id:)` 在各宿主的 Application Support 下创建 `<bundle-id>/DSHWorkspaces/<id>`。宿主可为当前账号和项目分配一个稳定、无斜杠的内部 ID，并把 `rootURL` 传给运行时初始化中的 `cwd`。引擎的会话状态目录需要位于工作区之外。

```swift
let workspace = try DSHWorkspace(id: projectWorkspaceID)
try await workspace.createDirectory("notes")
try await workspace.write(Data("ready".utf8), to: "notes/status.txt", replaceExisting: true)
let files = try await workspace.list("notes")
let contents = try await workspace.read("notes/status.txt")
let attachment = try await workspace.importFile(from: documentPickerURL)
let exported = try await workspace.exportFile(attachment, to: folderPickerURL)
```

单文件 import/export 使用系统选择器给出的作用域 URL，支持增量分块复制。读取默认上限为 8 MiB，宿主可以按文件类型指定其他上限。写入默认拒绝覆盖。验证时在两个项目根目录创建同名文件，复测创建目录、读写、覆盖冲突、相对路径非法输入和指向工作区外的符号链接。然后分别使用「在我的 iPhone」和 iCloud Drive 选择文件、取消选择和导出。

### 原生读取能力

`NativeCapabilities` 供宿主从原有界面调用。读取前通过 `status(for:)` 查询系统状态，在用户明确选择来源后调用 `requestAuthorization(for:)`，再通过相应查询方法取值。重新进入前台时读取状态以反映设置中撤销或限制授权。宿主如果还有独立的来源开关，按宿主开关决定是否调用。下列读取接口已编写，Apple 平台上的系统弹窗与真实结果待验收。

| 能力 | iOS 工程配置 | 查询与验收 |
| --- | --- | --- |
| 日历读取 | iOS 15/16 使用 `NSCalendarsUsageDescription`，iOS 17+ 使用 `NSCalendarsFullAccessUsageDescription` | 读写权限由 Apple 以完整访问方式显示，接口只读。查询最长 31 天、最多 100 条。向测试日历添加合成事件，分别测试拒绝、仅写、完整访问和撤销。 |
| 提醒事项读取 | iOS 15/16 使用 `NSRemindersUsageDescription`，iOS 17+ 使用 `NSRemindersFullAccessUsageDescription` | 读取所选时间段的未完成提醒，最多 100 条。添加已完成、逾期和本期合成提醒检查边界并复测权限撤销。 |
| 联系人按姓名搜索 | `NSContactsUsageDescription` | 只按宿主提供的明确姓名搜索，最多 25 条。iOS 18+ 返回 `.limited` 时，在系统已授权的联系人中查询。使用合成联系人验证拒绝、有限、完整和撤销。 |
| 图片 OCR | 无专用相册权限要求。图片数据由宿主的系统选择器或私有目录提供。 | Vision 准确模式，默认简体中文和美式英文，输入上限约 8 MB 和 1600 万像素。分别测试合成中英文、带方向信息的照片、格式错误与超限输入。 |
| 选定照片与文件 | 宿主显示 `PHPicker` 或 Files 选择器。 | `readSelectedPhoto(from:maxBytes:)` 读取已选项，`DSHWorkspace.importFile` 将选定文件导入工作区。模拟器已验证合成 PNG、大小限制和文件内容。 |
| 本机语音转写 | 宿主设置 `NSSpeechRecognitionUsageDescription` 并请求语音识别授权。 | `speechStatus(locale:)` 查询可用性。`transcribeAudio` 读取不超过 16 MiB 的工作区音频，要求系统提供该语言的本机模型。已验证缺用途声明时拒绝。 |
| 单次位置 | 宿主设置 `NSLocationWhenInUseUsageDescription` 并请求使用期间授权。 | `currentLocation()` 只取一次位置。模拟器使用合成坐标，验证授权及撤销后拒绝。 |
| 健康步数只读 | 健康或健身场景的宿主配置 HealthKit 能力及 `NSHealthShareUsageDescription`。 | `healthStepCount` 查询最长 31 天。HealthKit 保留读取许可状态的隐私，结果无样本时返回空值。宿主在本机管理数据用途。 [HealthKit 读取授权](https://developer.apple.com/documentation/healthkit/authorizing-access-to-health-data) |
| 一次性闹钟 | iOS/iPadOS 26 起支持。宿主配置 `NSAlarmKitUsageDescription` 并请求闹钟权限。 | 用户确认后可调用 `scheduleAlarm`，宿主保存闹钟 ID 以便列举、核对和取消。缺少用途说明时系统入口不可用。 [AlarmKit 指南](https://developer.apple.com/documentation/alarmkit/scheduling-an-alarm-with-alarmkit) |

宿主需为每个启用的权限提供本地化提示文案。`status(for:)` 会检查当前系统对应说明字段。服务输出停留在调用的进程，使用宿主消息、工作区或模型连接传送前需要宿主自行确定范围。目前这些服务通过 Swift 公开接口调用。

## Mini Apps

宿主可把模型生成的清单及静态 HTML、CSS、JavaScript 和图片打包成 `DSHMiniAppPackage`，或导入用户选取的同格式 JSON。包以路径索引 base64 资源，允许 128 个资源、6 MiB 资源数据及 10 MiB 编码后大小。宿主应在用户同意后安装。登录态使用 `DSHMiniAppStore.scoped(to:)`，以稳定的账号标识选择独立目录。

```swift
let store = try DSHMiniAppStore.scoped(to: accountID)
let package = try DSHMiniAppPackage(archive: selectedFileData)
let route = try await store.install(package)
let viewer = try await DSHMiniAppViewer.open(route, store: store)
```

保留 `viewer` 并在宿主界面呈现 `viewer.webView`。更新使用递增版本。`DSHMiniAppRoute.path` 可由宿主管理为深链接或快捷指令入口。每次打开创建新的临时 WebKit 数据环境，页面可加载包内本地资源。运行时设置资源、导航和网络策略，当前提供离线模式。App Store 发布涉及 Apple 4.7 的目录、内容管理、隐私及年龄分级要求。 [Apple 审核规则](https://developer.apple.com/app-store/review/guidelines/#third-party-software)

需要从 iPhone 或 iPad 主屏幕打开已安装的应用时，可接入完整验证 App 的 WidgetKit 示例，沿用产品的视觉样式、App Group 和当前账号路由。 [Mini App 主屏幕小组件](mini-app-home-widget.md)

宿主可提供经过签名的在线 Mini App 目录。`DSHMiniAppCatalogSource` 负责验证发布者和版本、生成安装预览、在确认后下载归档，并按发布者和账号持久化安装结果。 [在线 Mini App 目录](mini-app-catalog-ios.md)

## SDK 0.3 候选版

本地配置沿用 `DSHEmbeddedRuntime` 和 `DSHClient`。npm 归档通过 `DSHLocalRuntime.openClient(scope:)` 提供同一客户端，宿主可从该客户端开启 ACP。宿主管理 Swift 界面、账号、服务授权和用户确认。`DSHClient.featureSupport()` 在初始化前可调用，返回实际嵌入的 `dshVersion`，以及可用、需启用、需要外部服务或当前不可用的功能状态。带 `reason` 的状态可供宿主本地化。上游版本、各功能所需权限及验证范围见 [能力对照表](dsh-0.3-ios-capabilities.md)。

| 功能 | Swift 接口与调用条件 |
| --- | --- |
| 会话阅读 | `sessionReadingState(sessionID:)` 查询基线。订阅 `events()` 后通过 `DSHSessionReadingState(event:)` 接收状态变化。宿主显示已完成的轮次后用 `.acknowledge(throughTurn:)` 确认，用户的「标为已读」和「标为未读」分别用 `.read(throughTurn:)` 和 `.unread`。阅读标记在当前运行时进程内共享，重启后历史默认已读。 |
| 恢复中断 | 用 `sessionRecoveryState(sessionID:)` 读取待继续的轮次。用户确认后把返回的轮次传给 `continueInterruptedSession(sessionID:confirmedTurn:)`。从 `events()` 接收新一轮及工具审批事件。已取消、已继续、有待处理输入等情况会拒绝启动额外轮次。 |
| 侧栏会话 | 用 `session/history` 返回的 `seq` 指定要继承的最后一条事件并调用 `createSideConversation(sessionID:throughSequence:title:)`。用返回的 ID 打开 ACP，会话列表可通过持久化头部的 `origin` 和 `parentSession` 关联子会话。改名使用 `renameSideConversation(sessionID:title:)`。也可以使用现有的会话废纸篓接口处理已关闭的侧栏会话。 |
| Timeline | 初始化工作区或 `DSHRuntimeScope` 时设置 `enableTimeline: true`。工具执行走同一审批流。用 `timeline(sessionID:)` 获取上游任务树和讨论投影、事件水位及投影停止标记。宿主可在会话事件后刷新。移动组合关闭定时模型报告。 |
| GitHub PR | `DSHGitHubPullRequestReference(link:)` 接收用户选择的 GitHub PR 链接。用 `DSHGitHubPullRequestClient.pullRequest(_:)` 和 `files(_:page:)` 获取元数据和文本补丁。公开仓库可匿名读取，私有仓库需要宿主提供已获授权的 GitHub PR 读取凭据。宿主处理缺失补丁、远端分页上限和 HEAD 变更。 [GitHub Pull Requests API](https://docs.github.com/en/rest/pulls/pulls#list-pull-requests-files) |
| 提示时区 | `prompt(_:sessionID:timeZone:)` 接收 UTC 或 IANA 时区。省略参数时使用运行时的时区。 |

更新 App 时保持账号 scope ID 和相对于应用数据容器的工作区路径稳定。iOS 运行时用系统给出的应用数据目录识别原容器，仅重定位同一设备、同一相对路径的私有工作区。当打开的目标工作区不匹配时，运行时拒绝恢复写入。移动到其他目录或宿主时，通过会话归档导入完成重定位。 [实测与命令](dsh-0.3-ios-verification.md)
