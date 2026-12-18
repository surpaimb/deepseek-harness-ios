# dsh-ios-runtime

**让 DeepSeek Harness 在 iPhone 和 iPad App 进程内运行。** 通过 Swift 接收流式回复，在工具读取文件前交给用户审批，重开 App 后继续原会话。

[English](README.md) · [模拟器快速接入](docs/ios-quickstart-zh.md) · [npm](https://www.npmjs.com/package/dsh-ios-runtime) · [Issues](https://github.com/surpaimb/deepseek-harness-ios/issues) · [第三方声明](THIRD_PARTY_NOTICES.md)

这是基于 [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) 的独立 SDK。App 内嵌 DSH 和 NodeMobile，本地会话无需桌面 DSH 服务。宿主提供界面、账号、审批和模型配置。模型推理由配置的服务处理，提示词和获准读取的工具结果可能发送给该服务。

## 关闭 App 后继续原会话

第一轮约好周六在松风书店见。App 和模拟模型服务重启后，只问「我们约在哪里见面？」模拟服务从新请求携带的会话历史中读出了地点。两次启动显示的会话指纹都是 `875B4117`。

https://github.com/user-attachments/assets/622e0a6f-2bf6-4163-a348-0c0aa252bb48

[下载 MP4 原片](https://github.com/surpaimb/deepseek-harness-ios/releases/download/v0.3.0-rc.2/dsh-ios-demo.mp4) · 26 秒 · 中文字幕 · iPhone 模拟器 · 模拟模型 · 启动等待 10 倍速

录像使用独立 Swift 演示界面，自动发送两条预设消息。[快速接入示例](docs/ios-quickstart-zh.md)使用精简界面和固定回复。

## 安装 0.3 候选版

SDK `0.3.0-rc.2` 内嵌 DSH `0.3.0-rc.2` 和 NodeMobile `24.23.0`。本次修复两个切片携带构建机路径的问题。[变更记录](CHANGELOG.md) · [隔离构建本地归档](docs/node-ios.md#隔离构建)

npm 的 `next` 标签用于候选版，`latest` 仍指向稳定版 `0.2.0`。下面的命令固定安装本次候选版。

在装有 Xcode 和 Node.js 18 或更高版本的 Mac 上进入**宿主工程目录**。没有 `package.json` 时先执行 `npm init -y`。

```sh
npm install --save-exact dsh-ios-runtime@0.3.0-rc.2
./node_modules/.bin/dsh-ios-runtime prepare
```

在 Xcode 选择 **File → Add Package Dependencies → Add Local**，打开 `node_modules/dsh-ios-runtime/SDK`，将 **DSHLocalRuntime** 链接到 App target。npm 分发预编译引擎，SwiftPM 负责链接。提交 `package.json` 和 `package-lock.json`，让 CI 用 `npm ci` 安装相同版本。

**无账号体验**　按[快速教程](docs/ios-quickstart-zh.md)运行独立 SwiftUI 示例。第一次启动创建会话，第二次启动恢复原会话。示例使用本机模拟模型，无需真实密钥。SDK 最低支持 iOS/iPadOS 15，提供 arm64 真机和 Apple Silicon 模拟器切片。

## 宿主与 SDK 的分工

| 场景 | SDK 入口 | 宿主负责 |
| --- | --- | --- |
| 流式对话 | `openACP(scope:)`、`session/update` | 显示文本，按账号保存会话 ID，恢复界面历史 |
| 工具审批 | `session/request_permission` | 展示操作和目标，每次只回传一次用户决定 |
| MCP 工具 | `openClient(scope:)`、`featureSupport()` | 审核端点，管理授权和撤销 |
| 只读程序调用 | 可选产品 `DSHQuickJSPTC` | 选择预设，逐次审批工具调用，重置会话状态 |

iOS 对后台执行、系统进程和跨 App 操作有限制。桌面助手需要外部服务，部分工具需要系统授权或真实账号。以运行时返回的能力状态为准。模拟器和签名真机结果分开记录。

## 接入与验证

- [Swift 示例](Examples/Quickstart/AppACP.swift) · [SwiftUI 入口](Examples/Quickstart/QuickstartApp.swift) · [完整接入指南](docs/ios-integration.md) · [宿主接口](docs/host-integration.md)
- [0.3 能力对照表](docs/dsh-0.3-ios-capabilities.md) · [验收记录](docs/dsh-0.3-ios-verification.md) · [从源码构建](docs/developing-ios.md)
- [SDK 打包与校验](docs/runtime-distribution-ios.md) · [上游版本锁](engine/upstream-lock.json) · [引擎依赖锁](engine/package-lock.json)

仓库根 Swift 包用于源码开发。npm SDK 已包含 NodeMobile 24.23.0 和引擎资源。可选组件及完整验证 App 另有构建条件。0.3 仍为候选版，上线前需用自己的签名 App 和模型服务完成验收。

## 许可

本项目自有代码和文档采用 [MIT 许可](LICENSE)。再分发时请保留所选组件对应的[第三方许可及声明](THIRD_PARTY_NOTICES.md)。
