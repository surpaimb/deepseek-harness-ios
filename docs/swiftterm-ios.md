# iOS 工作区终端视图

`DSHSwiftTermTerminal` 是独立的可选 Swift 包。它用 SwiftTerm 1.10.0 显示已有 DSH 工作区终端的命令和输出。在 iOS 上，宿主可直接显示 `DSHWorkspaceTerminalView`，也可用控制器接到自己的界面。

完整验证 App 连接本机会话后，可从工具栏打开工作区终端并选择允许命令读取的文件。验证 App 随包提供 SwiftTerm 的 MIT 原文与源码版本记录。

## 构建

```bash
bash scripts/prepare-swiftterm-ios.sh
```

脚本从官方提交 `ca6f80ef534248d2f65c1b640656e3c9a270bfeb` 取得源归档并核对 SHA-256。可用 `DSH_SWIFTTERM_CACHE` 指向已保存的归档，并设 `DSH_SWIFTTERM_OFFLINE=1` 离线准备。暂存包保留上游未修改的 SwiftTerm 库及 MIT 许可证。本地 SwiftPM 依赖图只包含 DSHRuntime 和 SwiftTerm。 [SwiftTerm v1.10.0](https://github.com/migueldeicaza/SwiftTerm/releases/tag/v1.10.0) · [固定归档校验](../scripts/prepare-swiftterm-ios.sh)

把 `Optional/SwiftTermTerminal` 作为本地 Swift 包加入宿主，然后添加 `DSHSwiftTermTerminal` 产品。为当前账号的已初始化 DSH 客户端保留一个控制器。切换账号时用新客户端创建另一个控制器，以便每个实例保有自己的输出。

```swift
import DSHSwiftTermTerminal

@StateObject private var terminal: DSHWorkspaceTerminalController

// 在宿主视图的 init 中初始化。
_terminal = StateObject(wrappedValue: DSHWorkspaceTerminalController(client: client))

// 在宿主视图中声明。
DSHWorkspaceTerminalView(controller: terminal, workspaceFiles: selectedPaths)
```

## 输入与输出

- 视图从运行时获取命令列表。用户选命令、填参数或标准输入，再用运行按钮、参数框回车或 Command–Return 提交。每个参数按字面传递。普通命令读取宿主选定的工作区快照。Git 按现有终端约定在当前工作区执行。
- 控制器使用现有 `terminal/run` 和 `terminal/cancel` 方法，返回标准输出、标准错误、退出码、超时和取消状态。每个面板同时运行一条命令。宿主使用自有界面时，可调用 `loadCommands()`、`run(_:)` 和 `cancel()`。 [引擎接口](../engine/README.md)
- SwiftTerm 显示收到的文本和滚动记录。输入在系统表单中完成，渲染器不接收键盘转发。外部控制字符按可见文本显示，防止输出变成终端链接、剪贴板操作或布局指令。视图分别标记标准输出和标准错误，完整 RPC 结果仍可由调用方读取。

## 验证

```bash
bash scripts/smoke-swiftterm-ios.sh <iPad-simulator-UDID>
bash scripts/smoke-swiftterm-ios.sh --device-build
```

2026-12-13 在 iPad Pro 11 英寸（M5）、iPadOS 26.3.1 模拟器上通过九项。示例使用随包 NodeMobile 和真实 DSH 回环接口，检查字面参数、工作区快照、标准输入、SwiftTerm 缓冲区中的 Unicode 与标准错误、拒绝清单之外的命令、取消、超时，以及取消后继续运行。无效 YAML 触发预期的标准错误和退出码，Node Worker 同时输出了文件描述符警告。报告、构建日志和模拟器截图写入 `.artifacts/swiftterm-ios-*/`。

arm64 iPhoneOS 未签名构建通过。签名真机和独立的实体键盘操作尚未实测。
