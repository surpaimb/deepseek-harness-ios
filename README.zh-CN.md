# dsh-ios-runtime

**让 DeepSeek Harness 在 iPhone 和 iPad App 进程内运行。** 通过 Swift 接收流式回复，在工具读取文件前交给用户审批，重开 App 后继续原会话。

[English](README.md) · [安装](#安装) · [FinClaw 演示](#finclaw-工具审批) · [npm](https://www.npmjs.com/package/dsh-ios-runtime) · [Issues](https://github.com/surpaimb/deepseek-harness-ios/issues) · [第三方声明](THIRD_PARTY_NOTICES.md)

这是基于 [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) 的独立 SDK。App 内嵌 DSH 和 NodeMobile，本地会话无需桌面 DSH 服务。宿主提供界面、账号、审批和模型配置。模型推理由配置的服务处理，提示词和获准读取的工具结果可能发送给该服务。

## 选择版本

| SDK 版本 | npm 标签 | 内嵌 DSH | 接入教程 |
| --- | --- | --- | --- |
| [0.2.0 · 稳定版](https://github.com/surpaimb/deepseek-harness-ios/releases/tag/v0.2.0) | `latest` | `0.2.2-rc.5` | [在现有 App 接入 ACP](https://github.com/surpaimb/deepseek-harness-ios/blob/v0.2.0/docs/ios-integration.md) |
| [0.3.0-rc.2 · 候选版](https://github.com/surpaimb/deepseek-harness-ios/releases/tag/v0.3.0-rc.2) | `next` | `0.3.0-rc.2` | [用 SwiftUI 在模拟器验证会话恢复](https://github.com/surpaimb/deepseek-harness-ios/blob/v0.3.0-rc.2/docs/ios-quickstart-zh.md) |

两个版本都能通过 `DSHLocalRuntime.openACP(scope:)` 接收流式回复、审批工具调用和恢复会话。需要稳定版 Swift 接口时选 **0.2.0**。想试用 `openClient(scope:)`、MCP 工具按需加载或可选的 `DSHQuickJSPTC` 模块时，选 **0.3.0-rc.2**。`main` 分支的示例对应候选版。

**构建路径提示**　原始 0.2.0 npm 包的两个 NodeMobile 切片都含有构建机路径。0.3 候选版已重建两个切片并移除这些路径。如需再分发 0.2.0，请先阅读[隔离构建说明](https://github.com/surpaimb/deepseek-harness-ios/blob/v0.2.0/docs/node-ios.md#隔离构建)。

## 安装

在装有 Xcode 和 Node.js 18 或更高版本的 Mac 上进入**宿主工程目录**。没有 `package.json` 时先执行 `npm init -y`。以下两个安装命令**只选一个**，固定对应版本。

**稳定版**

```sh
npm install --save-exact dsh-ios-runtime@0.2.0
```

**候选版**

```sh
npm install --save-exact dsh-ios-runtime@0.3.0-rc.2
```

两个版本都在打开 Xcode 前执行以下命令。即使 npm 禁用了安装脚本，也可以手动准备 SDK。

```sh
./node_modules/.bin/dsh-ios-runtime prepare
test -f node_modules/dsh-ios-runtime/SDK/Package.swift
```

1. 在 Xcode 选择 **File → Add Package Dependencies → Add Local**，打开 `node_modules/dsh-ios-runtime/SDK`，将 **DSHLocalRuntime** 链接到 App target。
2. 核对 `node_modules/dsh-ios-runtime/SDK/RuntimeManifest.json` 中的 `deepSeekHarness` 与上表一致。两个版本都内嵌 NodeMobile `24.23.0`，最低支持 iOS/iPadOS 15，提供 arm64 真机和 Apple Silicon 模拟器切片。
3. 提交 `package.json` 和 `package-lock.json`。CI 在 `npm ci` 后执行同样的准备命令。切换版本后重新构建 App。

仓库根目录的 Swift 包用于源码开发。要链接预编译引擎，请使用 npm 安装出的本地 Swift 包。

## FinClaw 工具审批

**第二期 · 点了「允许一次」，Agent 还能再读同一个文件吗？** FinClaw 的 iOS 测试版接入 **0.3.0-rc.2**，用一份虚构财报演示工具审批。Agent 调用 `read_workspace_text` 时，App 收到来自 ACP 的 `session/request_permission` 请求，展示目标文件并请用户决定。FinClaw 是示例宿主，SDK 不依赖它。

https://github.com/user-attachments/assets/493b82c3-6e61-4e52-83dd-c22800fd11b9

视频对比了两次操作。点「拒绝」，工具读不到新数据。点「允许一次」，工具读出两期营收和净利润。营收增长 20%，净利润却下降 10%，净利率从 **10% 降到 7.5%**。

我们另外在同一会话里连续三次请求读取同一个文件。第一次拒绝，第二次允许一次，**第三次又弹出了审批框**。再次拒绝后，三次调用分别新增 **0、4、0** 个字段。之前读到的结果仍保留在会话历史中。

[观看 MP4](https://github.com/user-attachments/assets/493b82c3-6e61-4e52-83dd-c22800fd11b9) · 25 秒 · iPhone 模拟器实录 · 中文字幕和 AI 配音 · 等待已缩短。脚本驱动操作并计算指标，Mac 上的本地模型归纳趋势。

## 关闭 App 后继续原会话

**第一期**使用 **0.3.0-rc.2** 和 iPhone 模拟器。第一轮约好周六在松风书店见。App 和模拟模型服务重启后，只问「我们约在哪里见面？」模拟服务从新请求携带的会话历史中读出了地点。两次启动显示的会话指纹都是 `875B4117`。

https://github.com/user-attachments/assets/622e0a6f-2bf6-4163-a348-0c0aa252bb48

[下载 MP4 原片](https://github.com/surpaimb/deepseek-harness-ios/releases/download/v0.3.0-rc.2/dsh-ios-demo.mp4) · 26 秒 · 中文字幕 · 模拟模型 · 启动等待 10 倍速

录像使用独立 Swift 演示界面。按 [SwiftUI 快速教程](https://github.com/surpaimb/deepseek-harness-ios/blob/v0.3.0-rc.2/docs/ios-quickstart-zh.md)启动两次，即可用精简界面和固定回复验证新建与恢复会话，无需模型密钥。

## 宿主与 SDK 的分工

| 场景 | SDK 入口 | 宿主负责 |
| --- | --- | --- |
| 流式对话 | `openACP(scope:)`、`session/update` | 显示文本，按账号保存会话 ID，恢复界面历史 |
| 工具审批 | `session/request_permission` | 展示操作和目标，每次只回传一次用户决定 |
| 按需发现 MCP 工具（0.3） | `openClient(scope:)`、`featureSupport()` | 审核端点，管理授权和撤销 |
| 只读程序调用（0.3） | 可选产品 `DSHQuickJSPTC` | 选择预设，逐次审批工具调用，重置会话状态 |

iOS 对后台执行、系统进程和跨 App 操作有限制。桌面助手需要外部服务，部分工具需要系统授权或真实账号。以运行时返回的能力状态为准。模拟器和签名真机结果分开记录。

## 0.3 示例与验证

- [Swift 示例](Examples/Quickstart/AppACP.swift) · [SwiftUI 入口](Examples/Quickstart/QuickstartApp.swift) · [完整接入指南](docs/ios-integration.md) · [宿主接口](docs/host-integration.md)
- [0.3 能力对照表](docs/dsh-0.3-ios-capabilities.md) · [验收记录](docs/dsh-0.3-ios-verification.md) · [从源码构建](docs/developing-ios.md)
- [SDK 打包与校验](docs/runtime-distribution-ios.md) · [上游版本锁](engine/upstream-lock.json) · [引擎依赖锁](engine/package-lock.json)

[变更记录](CHANGELOG.md) · [隔离构建本地归档](docs/node-ios.md#隔离构建)。上线前请用自己的签名 App 和模型服务完成验收。

## 许可

本项目自有代码和文档采用 [MIT 许可](LICENSE)。再分发时请保留所选组件对应的[第三方许可及声明](THIRD_PARTY_NOTICES.md)。
