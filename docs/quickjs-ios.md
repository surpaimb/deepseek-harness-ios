# 工作区 JavaScript 脚本

`Optional/QuickJS` 为 iOS 宿主提供 QuickJS 2026-06-04。宿主让用户在工作区选择 UTF-8 脚本，通过 `DSHWorkspace` 读取一次源码，并将这份快照注册为 DSH 工具。工作区文件由宿主读取，传给解释器的是源码、文本输入和受限打印接口。每次运行创建独立的 JavaScript 上下文。 [QuickJS C API](https://www.bellard.org/quickjs/quickjs.html)

```swift
let program = try await DSHQuickJSProgram(selectedPath: selectedPath, from: workspace)
let tool = program.tool(name: "host_selected_javascript", description: "Run the JavaScript selected by the user.")
```

指定文件和时限后，将工具加入宿主的 `DSHHostToolDispatcher`，用 DSH 现有流程审批。模型提交 `stdin` 字符串。脚本通过全局 `input` 读取，并使用 `print(text)` 写入输出。脚本长度上限 64 KiB，输入 32 KiB，输出 8 KiB，按完整 UTF-8 字符截断。QuickJS 堆上限 16 MiB，栈阈值 256 KiB，进程内同一时刻执行一个脚本。默认时限为两秒，可由宿主设为 0.05 至 10 秒。取消和时限通过 QuickJS 中断回调执行。支持执行已入队的 Promise 任务。

构建链接 QuickJS 核心 C 文件。宿主桥接限定为字符串输入与打印，调用脚本通过模块加载和阻塞检查拦截导入与 `Atomics.wait`。宿主按产品发行渠道核对源码选择与发布规则。 [Apple App Store 审核规则](https://developer.apple.com/app-store/review/guidelines/)

## 宿主集成与验收

参照 [QuickJSSmoke](../Examples/QuickJSSmoke) 的工程，将 `DSHQuickJS.h` 加入 Swift 桥接头，并编入 `DSHQuickJS.m`、`DSHQuickJSProgram.swift` 以及上游核心 C 文件。QuickJS 归档的 SHA-256 固定为 `b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a`。构建保留上游 MIT 许可证。 [QuickJS 发行包与许可证](https://www.bellard.org/quickjs/)

```sh
scripts/smoke-quickjs-ios.sh <simulator-UDID>
scripts/smoke-quickjs-ios.sh --device-build
```

示例在 iPhone 17 Pro Max 模拟器（iOS 26.3.1）通过。实际验证了文件替换后保留已选源码快照、Unicode 截断、内存和时限边界、Swift 任务取消和后续运行。官方 DSH 发起两轮独立工具请求，用户拒绝的轮次保留拒绝结果，用户批准的轮次将处理后的 Unicode 标准输出返回合成模型。

arm64 iPhoneOS 无签名构建通过，示例最低系统版本为 iOS 17。签名真机安装待验收。

## Mobile PTC

本地 SDK 归档包含可选的 Swift Package 产品 `DSHQuickJSPTC`。这是由 DSH 模型生成一次性程序的只读预设。宿主用同一个已初始化的 `DSHClient` 启动 bridge，选择新会话预设，并继续用现有审批界面处理每次读取。工作区、UI 和账号仍由宿主配置。关闭 scope 前先停止 bridge。

```swift
import DSHQuickJSPTC

let bridge = try await DSHQuickJSPTCBridge.start(client: client)
let id = try await client.createSession()
try await client.selectSessionPreset("mobile-ptc", sessionID: id)

// Use the existing conversation and approval flow, then stop the bridge before closing the workspace scope.
try await bridge.stop()
```

DSH 在 NodeMobile 中解析并去除可擦除的 TypeScript 类型语法。Swift 将结果交给 QuickJS 的异步函数体。每次执行有独立的解释器堆和全局对象。只读绑定包括 `await tools.read_workspace_text({path})`、`await tools.list_workspace_directory({path, limit})` 和 `await tools.search_workspace_text({path, query, limit})`。每次调用单独审批，搜索使用区分大小写的字面字符串，并返回所选目录的相对路径和从 1 开始的行号。路径 `"."` 对应该会话当前工作目录。运行结果通过 `inspect(...values)` 返回有界文本。当前配置的程序源码上限为 32 KiB，绑定 JSON 请求及返回各 32 KiB，显示输出 8 KiB，QuickJS 堆 16 MiB、栈阈值 256 KiB。每次程序最多提出 16 次绑定请求，默认 12 秒且上限 30 秒，等待审批计入预算。

QuickJS 与宿主共用 App 进程。模块导入、进程沙箱、图片和更多工具绑定仍由官方外部 Host 提供。 [官方 PTC 接口](https://github.com/deepseek-ai/deepseek-harness/tree/3c8592f5417a5cb74e52832ac656260f3a3b58ee/packages/core/tool-registry-ptc)

### 会话内保留 QuickJS 状态

需要在同一个活跃会话中多次计算时，可以在新会话选择可选预设 `mobile-ptc-repl`。成功运行可以用 `globalThis.counter = 1` 等显式属性保留状态，下一次运行可以从 `globalThis.counter` 读取。这个预设的 `let`、`const` 和函数声明的作用域为当前异步函数体。需要跨轮保留顶层声明的会话可选用 Mobile PTC Scoped。

```swift
let bridge = try await DSHQuickJSPTCBridge.start(client: client)
let id = try await client.createSession()
try await client.selectSessionPreset("mobile-ptc-repl", sessionID: id)

// Use the normal prompt and approval flow. Reset explicitly when the user asks to clear program state.
try await bridge.resetRetainedProgram(sessionID: id)
try await bridge.stop()
```

状态存在于当前 Agent 的内存中。单个 bridge 最多保留两个解释器，各自受 16 MiB 堆上限约束。需要第三个解释器时，引擎释放最久未使用的空闲解释器。取消、超时、未处理的程序错误、变更工作目录、关闭会话和停止 bridge 会释放相关状态，宿主也可显式重置。关闭并重新载入会话、App 冷启动和会话归档恢复时，预设可以从会话日志恢复，解释器从空状态开始。

每次程序仍通过原有审批渠道单独发起只读绑定请求。当前轮次的 `tools` 只在函数体中可用。保存在全局对象上的旧工具函数在后续运行中被拒绝。宿主可通过 `featureSupport()` 的 `programToolRetainedState` 查询 bridge 是否已启用该能力。

### Mobile PTC Scoped

新会话选择 `mobile-ptc-scoped` 后，可以在一轮声明 `let count: number = 1`，下一轮用 `count += 1`，也可以在后续轮重新声明同名变量。支持顶层 `const`、`var`、函数、类、解构和 `await`，以及穿过顶层语句块提升的 `var`。后续单元复制当时的值，早先创建的闭包保留所属单元的词法绑定。

```swift
let bridge = try await DSHQuickJSPTCBridge.start(client: client)
let id = try await client.createSession()
try await client.selectSessionPreset("mobile-ptc-scoped", sessionID: id)

// Use the same prompt and approval flow. When the user requests a reset:
try await bridge.resetRetainedProgram(sessionID: id)
try await bridge.stop()
```

NodeMobile 去除可擦除的类型并扫描声明。QuickJS 保存声明的值和闭包并执行程序。每个会话最多 128 个声明，程序源码上限 32 KiB。该预设与 Mobile PTC REPL 共用两席解释器容量、堆上限、时限、逐次审批和状态生命周期。取消或任何编译及执行错误后，下一轮从空状态开始。宿主可查询 `featureSupport()` 的 `programToolScopedRepl`。

模型调用 `run_code` 时通过 `inspect(...values)` 返回文本。顶层 `return` 和静态导入按 scoped 语法拒绝。动态模块加载、Node 内置 API、进程隔离和沙箱提权仍由外部 Host 提供。 [上游声明转换](https://github.com/deepseek-ai/deepseek-harness/blob/3c8592f5417a5cb74e52832ac656260f3a3b58ee/packages/ptc-runtime/ptc-runtime-node/src/evaluators/scoped-repl.ts)

## 本机 JavaScript 插件

`DSHQuickJSPluginStore.swift` 随可选 QuickJS 适配器接入宿主。用户可以在宿主编写单文件脚本，或从工作区主动选择本地 UTF-8 JSON 插件包。包格式版本为 `1`，包含 `id`、`version`、`description` 和 `source`。ID 用小写字母、数字及下划线，版本用三段数字。脚本从全局 `input` 接收标准输入，并用 `print(text)` 返回结果。宿主可以用 `DSHQuickJSPluginPackage.archive()` 导出所选源码及元数据。 [Swift 插件接口](../Optional/QuickJS/DSHQuickJSPluginStore.swift)

完整验证 App 的「本机工具 → 本机 JavaScript 插件」可以编写脚本、从 Files 选择 JSON、查看源码与 SHA-256、安装、升级、启停和移除。构建脚本 `stage-quickjs-ios.sh` 为验证 App 和独立示例准备相同的 QuickJS 源码与许可证。 [完整 App 构建配置](../Examples/VerificationApp/project.local-js-plugins.yml)

「在线目录」可连接宿主配置的发布者，验签后下载单个 JavaScript 插件供用户审阅。 [目录格式、发布和验收](quickjs-plugin-catalog-ios.md)

宿主为每个账户提供与工作区分开的私有目录。通过 `preview(selectedPath:)` 或 `preview(_:)` 获取源码、SHA-256 和已安装版本，向用户展示后调用 `install(_:)`。安装和升级保留经确认的源码快照，并将该版本置为停用。用户可通过 `setEnabled(_:for:)` 改变状态，通过 `entries()` 查看已安装项，通过 `package(for:)` 从已安装源码开始编辑新版本，通过 `remove(_:)` 卸载。版本更新需要重新查看源码和启用。每个账户最多保存 12 个插件。

```swift
let store = try DSHQuickJSPluginStore(privateAccountDirectory: accountDirectory, workspace: workspace)
let review = try await store.preview(selectedPath: selectedPath)
if await approveInstallation(review) {
    let installed = try await store.install(review)
    if await approveEnablement(installed) {
        try await store.setEnabled(true, for: installed)
    }
}
// Use the same dispatcher that serves this initialized client's tool events.
let localTools = try await store.tools()
try await dispatcher.replaceManagedTools(localTools, client: client)
```

启用后，宿主用 `tools()` 创建工具定义，再通过 `DSHHostToolDispatcher.replaceManagedTools` 应用到当前运行时。工具名为 `host_javascript_plugin_<id>`。DSH 每次调用都请求用户批准，验证 App 显示完整 `stdin`。引擎将审批绑定到当时的工具注册，更新后等待中的旧审批无法运行新定义。存储层同时核对调用对应版本的启停状态。已批准且开始执行的脚本可经 DSH 取消，并受 QuickJS 时限约束。应用工具列表失败时，验证 App 保留已保存的变更，可以在插件面板重试。

插件包只包含一个脚本，在 QuickJS 中每次独立执行，仅接收输入并返回有界输出。对 App Store 发行，宿主须结合 2.5.2 评估用户源码是否增加或改变 App 功能，提供外部插件时按适用的 4.7 条款评估内容、数据同意与目录等要求。 [Apple App Review Guidelines 2.5.2](https://developer.apple.com/app-store/review/guidelines/#software-requirements) · [Apple App Review Guidelines 4.7](https://developer.apple.com/app-store/review/guidelines/#third-party-software)

iPhone 17e 模拟器（iOS 26.3.1）实测了本地安装、重开目录保留源码、实际 DSH 工具审批、停用后拒绝旧范围调用、升级后在新范围执行新版本、卸载及权限撤销。模型使用本机合成服务。

完整 App 的界面验收使用以下命令。测试模型通过本机回环服务返回合成内容。

```sh
bash scripts/smoke-verification-local-js-ios.sh <simulator-UDID>
```

iPhone 17 Pro Max 模拟器通过完整 App 界面测试。测试在同一会话中预览和安装脚本，分别拒绝和批准工具调用，升级后重新批准并核对输出，停用后确认模型的工具列表移除该插件，最后卸载。
