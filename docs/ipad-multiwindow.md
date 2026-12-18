# iPad 多窗口接入示例

独立示例位于 [Examples/MultiWindowSmoke](../Examples/MultiWindowSmoke)。每个窗口有自己的会话路由、输入、流式回复和待审批队列。示例使用本机回环地址上的测试模型，宿主接入时提供自己的模型配置。

- App 持有一个 `WindowRuntime`，把 `DSHEmbeddedRuntime`、当前账号的 scoped client 和工具分发器保留到进程结束。窗口打开时共用同一个启动任务。关闭单个窗口不关闭账号运行时。
- 每个 `WindowGroup` 路由值为一个 UUID，对应 DSH 的 `sessionId`。窗口接入时按该 ID 打开会话，并从 DSH 分页读取用户和助手的历史文本。窗口工具栏使用系统 `openWindow`，仅在系统报告支持多窗口时显示。 [SwiftUI WindowGroup](https://developer.apple.com/documentation/swiftui/windowgroup) · [UIKit iPad 多窗口](https://developer.apple.com/documentation/uikit/supporting-multiple-windows-on-ipad)
- 账号只开一条 DSH 事件流。宿主按消息携带的 `sessionId` 投递给当前窗口，并在进程级分发已批准的工具请求。每个窗口只提交自己持有的审批 ID。窗口状态采用弱引用，关闭后不会被运行时保留。

## 构建和复现

准备仓库现有的 NodeMobile XCFramework、Node、Xcode、XcodeGen 和 `rg`，然后运行下列命令。用已启动的 iPad 模拟器 ID 替换占位值。

```bash
scripts/smoke-ipad-multiwindow.sh <iPad-simulator-UDID>
scripts/smoke-ipad-multiwindow.sh --device-build
```

可省略参数生成模拟器 App。手动体验时先在 Mac 上启动测试模型，再在模拟器安装和打开 App。用工具栏按钮打开另一个会话窗口，分别发送消息。

```bash
node Examples/MultiWindowSmoke/model-fixture.mjs /tmp/dsh-window-model-port 8126
```

自动验收从第一个场景调用系统 `openWindow`，取两个真实 `UIWindowScene` 各自的持久标识。回环模型等这两个会话同时发出请求，再返回对应的工具调用。窗口 A 自动批准一次并收到 A 的执行结果，窗口 B 拒绝且未执行其工具。两个窗口还分别通过 `session/history` 读回本轮消息。自动审批只在验收运行中启用。报告与模型记录分别写入 `.artifacts/ipad-windows-*/report.json` 和 `.artifacts/ipad-windows-*/model.log`。

## 实测结果

2026-12-13 在 iPad Pro 11 英寸（M5）模拟器的 iPadOS 26.3.1 上通过。报告记录了两个不同的系统场景和 DSH 会话、一次运行时启动、两次独立审批，以及 A 执行一次、B 执行零次。两窗口均按各自会话 ID 读回历史文本。

arm64 iPadOS 未签名构建通过。签名真机、并排布局，以及由系统销毁场景或 App 重启后恢复窗口，尚未实测。
