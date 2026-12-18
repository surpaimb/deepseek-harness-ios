# dsh-ios-runtime 0.2.0 发布包指南

`dsh-ios-runtime` 是面向 iPhone、iPad App 的独立 DeepSeek Harness SDK。iOS 宿主通过 `DSHLocalRuntime` 在自己的进程内启动 DSH，用 ACP 接收会话更新和工具审批。宿主管理产品界面、账号、工作区与模型配置，模型推理由所配置的服务处理。 [npm 版本页](https://www.npmjs.com/package/dsh-ios-runtime/v/0.2.0) · [DeepSeek Harness 上游](https://github.com/deepseek-ai/deepseek-harness) · [Agent Client Protocol v1](https://agentclientprotocol.com/protocol/v1/overview)

## 从 npm 安装

在宿主项目的 `package.json` 所在目录执行。新建的原生项目可先执行 `npm init -y`。将 `package.json` 和 `package-lock.json` 随宿主一起纳入版本控制。

```sh
npm install --save-exact dsh-ios-runtime@0.2.0
test -f node_modules/dsh-ios-runtime/SDK/Package.swift
```

在 Mac 上，安装脚本会解压 Swift SDK。CI 使用 `npm ci` 按锁文件安装。采用禁用安装脚本策略的构建可以显式解压已安装的同一版本。

```sh
npm ci --ignore-scripts
./node_modules/.bin/dsh-ios-runtime prepare
```

| 环境 | 0.2.0 的安装和运行范围 |
| --- | --- |
| 构建机 | 使用带完整 Xcode 的 Mac。npm 安装器要求 Node.js 18 或更高版本。`0.1.0` 在 Apple Silicon Mac 与 Xcode 27.2 上验收。 |
| iPhone、iPad | Swift Package 的最低部署目标为 iOS 15。真机和 Apple Silicon 上的 iOS 模拟器均使用 arm64 切片。Xcode 为目标平台选择对应二进制。 |
| macOS 宿主 | Swift Package 的最低部署目标为 macOS 13。运行 DSH 时使用宿主提供的 Node.js 24.23.0，可通过 `desktopNodeExecutable` 指定位置。 |
| SDK 内容 | Swift 接口、iOS NodeMobile、DSH `0.2.2-rc.5` 与随包许可。包括 ACP 会话、工作区、流式更新和工具审批。Python、FFmpeg 等可选原生组件需要单独接入。 |

## 链接到 Xcode

1. 打开宿主的 Xcode 工程或 workspace，选择 **File → Add Package Dependencies → Add Local**。
2. 选择 `node_modules/dsh-ios-runtime/SDK`，将 **DSHLocalRuntime** 添加到 App target。
3. 在 Swift 中使用 `import DSHLocalRuntime`。SwiftPM 管理 NodeMobile 和随包 Engine 资源。使用宿主自己的 App ID 与开发签名在 iPhone 上运行。 [Apple 本地 Swift Package 文档](https://developer.apple.com/documentation/xcode/editing-a-package-dependency-as-a-local-package)

确认发布包和 SDK 的内容完整。

```sh
npm ls dsh-ios-runtime
cd node_modules/dsh-ios-runtime/SDK
cat RuntimeManifest.json
shasum -a 256 -c SHA256SUMS
```

## 打开 ACP 连接

每个 App 进程保留一个 `DSHLocalRuntime`。为当前账号提供稳定的作用域标识，并在 App 沙盒内创建独立的运行时存储目录和已授权工作区。模型配置从宿主的凭据存储读取。下例假定这几个值已由宿主提供，并在主 actor 上运行。

```swift
import DSHLocalRuntime

let runtime = DSHLocalRuntime(dataDirectory: appPrivateRuntimeDirectory)
let connection = try await runtime.openACP(scope: DSHRuntimeScope(
    id: stableAccountScopeID,
    workspace: canonicalWorkspaceURL,
    model: hostModelConfiguration
))
try await connection.send(.object([
    "jsonrpc": .string("2.0"),
    "id": .integer(1),
    "method": .string("initialize"),
    "params": .object(["protocolVersion": .integer(1), "clientCapabilities": .object([:])])
]))
```

使用唯一的请求 ID 从 `connection.frames` 匹配回复。握手成功后用 `session/new` 创建会话，用 `session/prompt` 发送消息。用 `session/update` 渲染回复增量，在宿主处理 `session/request_permission` 并返回用户决定。一个任务负责读取这个连接的所有入站帧。 [ACP 提示轮次](https://agentclientprotocol.com/protocol/v1/prompt-turn) · [ACP 工具调用](https://agentclientprotocol.com/protocol/v1/tool-calls)

先创建工作区，再用 `realpath` 解析物理路径。将同一个规范化 URL 传给 `DSHRuntimeScope`，并在 `session/new`、`session/resume` 的 `cwd` 中使用其路径。iOS 可能以 `/var` 别名返回目录，DSH 的工作区边界会检查实际路径。将会话 ID 按账号和工作区保存。冷启动重新握手后用原 ID 恢复，在界面从宿主自己的历史存储恢复先前消息。退出或换账号时调用 `try await runtime.close()`，再为下一账号打开作用域。 [ACP 会话建立与恢复](https://agentclientprotocol.com/protocol/v1/session-setup)

## 验收首条对话

1. 用测试账号从宿主界面发出一条消息，核对 ACP 回复更新先于本轮完成回执。
2. 在已授权的工作区放置测试文本，让智能体请求读取。检查审批卡对应实际操作，允许一次后核对工具结果，拒绝后核对模型未收到文件内容。
3. 终止 App 进程并重新打开，确认以原会话 ID 续聊。切换账号后检查凭据、工作区、聊天和审批都按账号隔离。

请使用模拟模型验证首次启动、工具批准与拒绝，以及强制退出后恢复同一会话。真实账号、系统权限和签名由宿主另行验证。

## 商用与分发许可

本项目自有代码及文档适用 MIT 许可，版权署名为 `surpaimb`。第三方可以商用、修改和再分发，包括将 SDK 集成到其 App 中，并随 App 分发。分发时保留版权和许可声明。DeepSeek Harness、NodeMobile 及其他第三方组件适用各自的许可条款。 [MIT 许可说明](https://opensource.org/license/mit)

打包流程在 npm 包和解压后的 SDK 根目录提供项目 `LICENSE`，并在随 App 打包的 `Engine/Licenses/DSH-iOS-Runtime-MIT.txt` 提供一份副本。`Engine/Licenses/` 和随包依赖目录包含第三方许可，其中 `CPython-Wasm-3.13.2.txt` 对应 just-bash 随包 CPython WebAssembly 构建的上游版本。 [CPython 上游许可](https://github.com/python/cpython/blob/v3.13.2/LICENSE)

## 从源码构建分发包

公开标签 `v0.2.0` 使用独立的源码提交。历史 npm 包保留原构建提交号，详见[源码核对](verification.md)。自 `0.2.0` 起，SDK 的主版本号和次版本号与随包的 DeepSeek Harness 一致，SDK 补丁版本独立递增。`0.2.0` 固定携带 DSH `0.2.2-rc.5`，准确的 DSH 版本记录在 `RuntimeManifest.json` 中。

已发布的 SDK `0.1.1` 同样携带 DSH `0.2.2-rc.5`。适配 DSH `0.3.x` 时，单独验证 Swift 接入、ACP 会话和工具审批、已有会话恢复，以及模拟器和签名真机上的运行情况，再发布 SDK `0.3.x`。

在运行时源码目录使用 Apple Silicon Mac、完整 Xcode 和 Node.js 24.23.0。准备 `Vendor/NodeMobile.xcframework` 的真机和模拟器切片后生成 npm 包。

```sh
bash scripts/build-node-ios.sh --build
bash scripts/package-ios-runtime.sh .artifacts/dsh-ios-runtime-0.2.0.tgz
```

`RuntimeManifest.json` 记录打包时的源码提交、DSH 与 Node 版本。重新构建的本地产物可用 `npm install /path/to/dsh-ios-runtime-0.2.0.tgz` 安装到独立测试项目。
