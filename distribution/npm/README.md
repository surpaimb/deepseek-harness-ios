# dsh-ios-runtime

[GitHub](https://github.com/surpaimb/deepseek-harness-ios) · [Release notes](https://github.com/surpaimb/deepseek-harness-ios/blob/main/CHANGELOG.md) · [Issues](https://github.com/surpaimb/deepseek-harness-ios/issues)

Embed [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) in an iPhone or iPad app with Swift. DSH runs in the app process. The app owns UI, account isolation, credentials and permission prompts. Inference and approved context go to the model service you configure.

在 iPhone 和 iPad App 进程内运行 DSH。宿主负责界面、账号隔离、模型配置和审批。模型服务可能收到提示词及工具结果。本地会话无需电脑端 DSH 服务。

## Installation · 安装

Use a Mac with Xcode and Node.js 18+. From the app directory, run `npm init -y` if there is no npm manifest. This preview pairs SDK `0.3.0-rc.2` with DSH `0.3.0-rc.2`. Both NodeMobile slices have been rebuilt to remove build-machine paths. Rebuild your app after updating.

在 Mac 上进入 App 工程目录。首次接入可先运行 `npm init -y`。本次候选版修复了两个切片携带构建机路径的问题。更新依赖后请重新构建 App。

```sh
npm install --save-exact dsh-ios-runtime@0.3.0-rc.2
./node_modules/.bin/dsh-ios-runtime prepare
test -f node_modules/dsh-ios-runtime/SDK/Package.swift
```

In Xcode, choose **File → Add Package Dependencies → Add Local** and select `node_modules/dsh-ios-runtime/SDK`. Link **DSHLocalRuntime** to the app target. Requires iOS/iPadOS 15+ on arm64 hardware or an Apple Silicon simulator.

在宿主工程安装 npm 包后，将上面的 SDK 目录作为本地 Swift Package 添加到 Xcode，链接 `DSHLocalRuntime`。在 CI 上运行 `npm ci --ignore-scripts` 后再运行相同的 `prepare` 命令。此命令只解压随包资源，已准备好的 SDK 可直接复用。

## First session · 首次会话

1. Keep one `DSHLocalRuntime` per process. Open `openACP(scope:)` with a stable account scope and a canonical workspace. Keep runtime data outside that workspace.
2. Send ACP `initialize`, then `session/new` and `session/prompt`. Consume `connection.frames` with one reader. Render `session/update` and handle `session/request_permission` with an explicit user decision.
3. Use `session/resume` with the original ID and workspace on relaunch. Call `try await runtime.close()` before switching accounts.

先创建工作区并用 `realpath` 规范路径。工作区和会话的 `cwd` 使用同一路径。每条审批只答复一次，关闭审批界面时返回取消。可选 Swift 产品 `DSHQuickJSPTC` 提供受限的只读程序调用。

[Swift quickstart](https://github.com/surpaimb/deepseek-harness-ios/blob/main/docs/ios-quickstart-en.md) · [中文教程](https://github.com/surpaimb/deepseek-harness-ios/blob/main/docs/ios-quickstart-zh.md) · [ACP](https://agentclientprotocol.com/protocol/v1/overview)

The original SDK code uses [MIT](https://github.com/surpaimb/deepseek-harness-ios/blob/main/LICENSE). See `LICENSE`, `SDK/RuntimeManifest.json`, `SDK/Sources/DSHLocalRuntime/Engine/Licenses/` and the individual dependency notices. 保留项目和第三方许可声明。
