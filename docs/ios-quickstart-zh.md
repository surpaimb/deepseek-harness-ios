# 用 Swift 跑通第一轮 DSH 会话

[English](ios-quickstart-en.md) · [SDK 首页](../README.zh-CN.md) · [完整接入指南](ios-integration.md)

用一个新建的 SwiftUI App 验证两次启动。第一次由 App 内的 DSH 创建会话，第二次恢复同一会话并继续发送消息。Mac 上的本地夹具返回固定的流式回复。整个示例无需账号或付费模型。

准备 Apple Silicon Mac、Xcode、arm64 iPhone 或 iPad 模拟器，以及包含 [Examples/Quickstart](../Examples/Quickstart) 的本仓库源码。npm 安装器支持 Node.js 18 及以上，运行夹具建议用项目锁定的 24.23.0。本例固定 SDK `0.3.0-rc.2`，内嵌 DSH `0.3.0-rc.2`。

## 1. 启动模拟模型

下载示例源码并保持服务运行。已有源码时，在仓库根目录只执行最后一条命令即可。夹具只监听 Mac 的本机回环地址。真机的回环地址指向手机自身，本示例请使用模拟器。

```sh
git clone --depth 1 --branch v0.3.0-rc.2 https://github.com/surpaimb/deepseek-harness-ios.git
cd deepseek-harness-ios
node Examples/VerificationApp/mock-model.mjs
```

终端应显示端口 `41727`。示例内置的是夹具占位值，请勿在代码中填入真实密钥。

## 2. 给独立 App 安装 SDK

在 Xcode 创建 **iOS → App**，选择 SwiftUI 和 Swift。在另一个终端进入**新 App 的工程目录**，与 `.xcodeproj` 同级。如果还没有 `package.json`，先运行 `npm init -y`。

```sh
npm install --save-exact dsh-ios-runtime@0.3.0-rc.2
./node_modules/.bin/dsh-ios-runtime prepare
test -f node_modules/dsh-ios-runtime/SDK/Package.swift
cat node_modules/dsh-ios-runtime/SDK/RuntimeManifest.json
```

核对清单中的 `deepSeekHarness` 为 `0.3.0-rc.2`，`nodeVersion` 为 `24.23.0`。显式执行 `prepare` 也适用于禁用安装脚本的项目。提交 `package.json` 和 `package-lock.json`。在 CI 上先执行 `npm ci --ignore-scripts`，再用同一条 `prepare` 命令解压 SDK。

1. 在 Xcode 选择 **File → Add Package Dependencies → Add Local**，选中 **`node_modules/dsh-ios-runtime/SDK`**。将 **DSHLocalRuntime** 添加到 App target。保留依赖包自己的 Swift 语言版本设置。
2. 仅在新建的测试工程里，用 [QuickstartApp.swift](../Examples/Quickstart/QuickstartApp.swift) 替换自动生成的 `@main` 入口，同时复制 [AppACP.swift](../Examples/Quickstart/AppACP.swift) 到相同 target。整个测试 App 只保留一个 `@main`。
3. 选择 arm64 iPhone 或 iPad 模拟器并运行。SDK 最低部署版本为 iOS 15。此示例无需签名真机或额外的 QuickJS 产品。

## 3. 验证启动与恢复

| 操作 | 预期界面 |
| --- | --- |
| 首次启动，等待对话结束 | `New session · end_turn` 和「设备测试答复已完成。」 |
| 在 Xcode 停止进程，不卸载，直接再次运行 | `Resumed · end_turn` 和同一夹具生成的新回复 |
| 结束测试 | 停止 App，回到夹具终端按 Control-C |

首次加载引擎可能超过十秒，请等到出现 `end_turn`。模型请求失败先核对端口 41727 和夹具进程。恢复失败时检查账号作用域、原会话 ID 和工作区物理路径。卸载示例会清空它的本地历史。

## 4. 接入自己的界面

已有 App 保留自己的入口，可参考 [AppACP.swift](../Examples/Quickstart/AppACP.swift) 的串行 ACP v1 调用。进程内持有一个 `DSHLocalRuntime`，为不同账号、项目分配稳定且不含个人信息的作用域 ID。先创建工作区，再通过 `realpath` 解析实际目录。账号作用域和 ACP 的 `cwd` 使用同一路径，运行时持久数据放在工作区外。

- 用 `openACP(scope:)` 打开作用域。需要查询功能支持时，先调用 `openClient(scope:)`，再用该客户端的 `openACP()`。同一时间只打开一个作用域。
- 用一个读循环接收 `connection.frames`。等 `initialize` 成功后调用 `session/new` 或 `session/resume`。按作用域保存会话 ID。展示 `agent_message_chunk` 增量，以匹配的 `session/prompt` 响应确认本轮完成。界面历史由宿主另行恢复。
- 纯文本示例会取消所有工具请求。产品接入时按 `toolCallId` 关联操作和目标，展示当次选项，用 `answerPermission` 回传一次用户所选的 `optionId`。关闭审批框表示取消。停止时发送 `session/cancel`，取消待决审批并继续读到原轮次结束。
- 宿主从受保护存储读取凭据，连接可信 HTTPS 模型服务。提示词及获准使用的工具结果可能发送给该服务。切换账号前关闭原作用域。签名真机和真实服务需要单独验收。

[ACP 会话协议](https://agentclientprotocol.com/protocol/v1/session-setup) · [工具审批](https://agentclientprotocol.com/protocol/v1/tool-calls) · [第三方声明](../THIRD_PARTY_NOTICES.md)
