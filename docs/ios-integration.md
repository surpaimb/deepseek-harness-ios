# 在 iOS App 内运行 DeepSeek Harness

`dsh-ios-runtime@0.2.0` 将 DeepSeek Harness、NodeMobile 和 Swift 接口打包在一起。DSH 在宿主 App 进程内执行，会话、工具和工作区都在本机。模型推理请求由宿主配置的服务处理。App 用自己的账号、聊天界面和权限确认流程连接运行时，调用入口是 `DSHLocalRuntime` 和标准 ACP v1 消息。

## 安装并链接

在宿主工程的 npm 项目目录执行以下命令，并提交 `package.json` 和 `package-lock.json`。准备 SDK 需要 macOS 和 Node.js 18 或更高版本。包内供 iOS 使用的 Node 是 24.23.0，DSH 是 0.2.2-rc.5。[npm 版本页](https://www.npmjs.com/package/dsh-ios-runtime/v/0.2.0)

```sh
npm install --save-exact dsh-ios-runtime@0.2.0
test -f node_modules/dsh-ios-runtime/SDK/Package.swift
```

`postinstall` 会解压 `SDK`。CI 可缓存 npm 缓存目录，并用 `npm ci --prefer-offline` 按锁文件安装。缓存中已有锁文件所需的全部内容时，可以用 `npm ci --offline`。CI 禁用安装脚本时，在 `npm ci --ignore-scripts` 后单独运行下面的本地命令。运行 Xcode 构建前先确认清单存在。[npm ci 文档](https://docs.npmjs.com/cli/v11/commands/npm-ci/)

```sh
./node_modules/.bin/dsh-ios-runtime prepare
test -f node_modules/dsh-ios-runtime/SDK/Package.swift
```

如需核对解压后的 SDK 文件，可在 `SDK` 目录运行 `shasum -a 256 -c SHA256SUMS`。

在 Xcode 选择 **File → Add Package Dependencies… → Add Local…**，选择 `node_modules/dsh-ios-runtime/SDK`，为主 App target 添加 **`DSHLocalRuntime`**。工程使用相对路径引用本地包，CI 在同一位置安装。SwiftPM 会按目标平台链接并嵌入 NodeMobile，同时打包 DSH 引擎资源。真机安装使用宿主自己的 Bundle ID、签名和设备授权。[在 Xcode 添加包](https://developer.apple.com/documentation/xcode/adding-package-dependencies-to-your-app/) · [真机开发签名](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices)

SDK 声明的最低部署目标是 iOS/iPadOS 15，清单使用 Swift tools 5.9。发布包有两个 64 位 arm64 切片，分别用于 iPhone/iPad 真机和 Apple Silicon 模拟器。接入核心会话、工具审批和工作区只需这个 Swift 产品。额外原生能力的打包范围见[发布说明](runtime-distribution-ios.md)。

## 账号、凭据和工作区

- 每个 App 进程持有一个 `DSHLocalRuntime`，同一时间打开一个账号作用域和一条 ACP 连接。用 `Application Support` 中的私有目录保存运行时状态。用宿主持久保存的 UUID 等不透明标识作为 `scope.id`，给每个账号及需要隔离的角色或空间分配独立标识和目录。
- 用 Keychain 保存模型凭据。打开作用域时，把读出的 Key、模型 ID 和服务配置传入 `DSHModelConfiguration`。例如使用 `openai-compatible` 时传入受信任的 HTTPS API 基地址及该服务支持的模型 ID。会话文本及经工具读取的内容可能由 DSH 作为模型上下文发送给配置的模型服务。日志只记录脱敏后的错误类别与状态。
- 先建工作区目录，再用 `realpath` 取得规范路径。同一个 URL 用于 `DSHRuntimeScope.workspace`，其绝对路径用于 `session/new` 和 `session/resume` 的 `cwd`。签名 iPhone验收中，沙盒路径别名触发过工作区边界判断，使用 `realpath` 后完成了工具调用。每次启动重新从当前容器计算路径，持久化作用域标识和会话 ID。
- 登出或切换作用域时，停止当前任务并等待 `try await runtime.close()`，再打开下一作用域。把界面消息和会话 ID 存入当前账号的记录，冷启动后先恢复界面，再恢复 ACP 会话。

`DSHModelConfiguration` 的 `provider` 选择适配器，`model` 使用该服务接受的模型 ID。自定义兼容服务把 HTTPS API 基地址传给 `baseURL`，由适配器拼接请求路径。

| `provider` | 服务协议与地址 |
| --- | --- |
| `deepseek-official` | 使用 DSH 的 DeepSeek 官方适配器。 |
| `openai-compatible` | OpenAI Chat Completions。基地址通常以 `/v1` 结尾。 |
| `anthropic-compatible` | Anthropic Messages。传 API 源地址，适配器附加 `/v1/messages`。 |
| `gemini-compatible` | Gemini Generate Content。默认基地址以 `/v1beta` 结尾。 |
| `ethergate` | OpenAI Chat Completions。运行时使用固定基地址 `https://ethergate.cn/v1`。 |

## 接通 ACP v1

下面的示例一次只发起一条需要等待响应的 RPC，并且让一个读循环消费 `frames`。`onFrame` 将通知和服务端请求交给宿主的界面状态处理器。用户选择或取消时，界面通过同一连接发回审批结果或停止通知。[会话建立与恢复](https://agentclientprotocol.com/protocol/v1/session-setup) · [回复、工具审批与取消](https://agentclientprotocol.com/protocol/v1/prompt-turn)

```swift
import Darwin
import DSHLocalRuntime
import Foundation

enum ACPError: Error {
    case workspacePath, busy, unsupportedVersion, missingSession, streamEnded, invalidPermission
    case resumeUnavailable
    case remote(code: Int?)
}

@MainActor
final class AppACP {
    private let runtime: DSHLocalRuntime
    private let peer: DSHACPConnection
    private let cwd: String
    private var nextID = 0
    private var pending = false

    static func makeRuntime() throws -> DSHLocalRuntime {
        let support = try FileManager.default.url(for: .applicationSupportDirectory,
                                                  in: .userDomainMask, appropriateFor: nil, create: true)
        return DSHLocalRuntime(dataDirectory: support.appendingPathComponent("DSHRuntime", isDirectory: true))
    }

    static func open(runtime: DSHLocalRuntime, scopeID: String,
                     model: DSHModelConfiguration) async throws -> AppACP {
        let workspace = try DSHWorkspace(id: scopeID)
        guard let path = realpath(workspace.rootURL.path, nil) else { throw ACPError.workspacePath }
        defer { free(path) }
        let url = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let peer = try await runtime.openACP(scope: .init(id: scopeID, workspace: url, model: model))
        return AppACP(runtime: runtime, peer: peer, cwd: url.path)
    }

    private init(runtime: DSHLocalRuntime, peer: DSHACPConnection, cwd: String) {
        self.runtime = runtime
        self.peer = peer
        self.cwd = cwd
    }

    func start(savedID: String?) async throws -> String {
        let hello = try await request("initialize", [
            "protocolVersion": .integer(1), "clientCapabilities": .object([:])
        ])
        guard hello["protocolVersion"]?.integer == 1 else { throw ACPError.unsupportedVersion }
        var params: [String: DSHValue] = ["cwd": .string(cwd), "mcpServers": .array([])]
        if let savedID {
            guard hello["agentCapabilities"]?["sessionCapabilities"]?["resume"]?.object != nil else {
                throw ACPError.resumeUnavailable
            }
            params["sessionId"] = .string(savedID)
            _ = try await request("session/resume", params)
            return savedID
        }
        guard let id = try await request("session/new", params)["sessionId"]?.string else {
            throw ACPError.missingSession
        }
        return id
    }

    func prompt(_ text: String, sessionID: String, onFrame: (DSHValue) -> Void) async throws -> DSHValue {
        try await request("session/prompt", [
            "sessionId": .string(sessionID),
            "prompt": .array([.object(["type": .string("text"), "text": .string(text)])])
        ], onFrame: onFrame)
    }

    func answerPermission(_ frame: DSHValue, optionID: String?) async throws {
        guard frame["method"]?.string == "session/request_permission", let id = frame["id"] else {
            throw ACPError.invalidPermission
        }
        var outcome: [String: DSHValue] = ["outcome": .string("cancelled")]
        if let optionID {
            let options = frame["params"]?["options"]?.array ?? []
            guard options.contains(where: { $0["optionId"]?.string == optionID }) else {
                throw ACPError.invalidPermission
            }
            outcome = ["outcome": .string("selected"), "optionId": .string(optionID)]
        }
        try await peer.send(.object([
            "jsonrpc": .string("2.0"), "id": id, "result": .object(["outcome": .object(outcome)])
        ]))
    }

    func cancel(sessionID: String) async throws {
        try await peer.send(.object([
            "jsonrpc": .string("2.0"), "method": .string("session/cancel"),
            "params": .object(["sessionId": .string(sessionID)])
        ]))
    }

    func close() async throws {
        try await runtime.close()
    }

    private func request(_ method: String, _ params: [String: DSHValue],
                         onFrame: (DSHValue) -> Void = { _ in }) async throws -> DSHValue {
        guard !pending else { throw ACPError.busy }
        pending = true
        defer { pending = false }
        nextID += 1
        let id = DSHValue.integer(nextID)
        try await peer.send(.object([
            "jsonrpc": .string("2.0"), "id": id, "method": .string(method), "params": .object(params)
        ]))
        for try await frame in peer.frames {
            if frame["method"] != nil {
                onFrame(frame)
                continue
            }
            guard frame["id"] == id else { continue }
            if let error = frame["error"] { throw ACPError.remote(code: error["code"]?.integer) }
            return frame["result"] ?? .null
        }
        throw ACPError.streamEnded
    }
}
```

用 `makeRuntime()` 创建进程级实例，给 `AppACP.open` 传入实例、账号作用域和模型配置。首次用 `start(savedID: nil)`，收到 `sessionId` 后立即保存。重开 App 时用原 `scopeID` 和保存的 `sessionId` 调 `start(savedID:)`，再用返回的 ID 发送 `prompt`。`session/resume` 恢复 DSH 的上下文，界面用自己的本地记录展示历史。初始化失败或流中断时，关闭原运行时作用域后再重新握手，避免直接重发可能已执行过的操作。

- **流式回复**　`session/update` 的 `params.sessionId` 对应当前会话。`params.update.sessionUpdate` 为 `agent_message_chunk` 且 `content.type` 为 `text` 时，将 `content.text` 追加到当前回复。用 `session/prompt` 的响应确认回合结束和 `stopReason`。
- **工具审批**　从 `tool_call` 更新缓存操作详情，按 `toolCallId` 关联后续 `session/request_permission`。展示工具和目标，待用户选择后传入原始请求帧及对应的 `optionId`。用户拒绝时选择引擎给出的拒绝选项，关闭审批框则传 `nil`。每条审批只答复一次。
- **停止**　用户按停止后发送 `session/cancel`，用 `answerPermission(_:optionID: nil)` 回复所有待处理的审批请求，并关闭审批界面。继续消费更新，对停止期间收到的审批也回复 `cancelled`，直到原 `session/prompt` 以 `stopReason: cancelled` 结束。给回合绑定 UI 状态，防止迟到的更新写入下一个回合。

## Capacitor 宿主

在宿主的 iOS target 链接 `DSHLocalRuntime`，由 Capacitor 的 Swift 插件持有运行时。把 `session/update` 的文本增量和 `session/request_permission` 转成 WebView 事件。WebView 用原有界面展示工具目标和可选操作，选择后将原生请求对应的 `optionId` 交回 Swift 插件。会话恢复也由该插件在原作用域中完成。宿主按平台探测能力，在业务层复用事件和操作契约。 [Capacitor 桥接参考](../Examples/Capacitor/README.md)

## 排查与验收

| 现象 | 核对 |
| --- | --- |
| Xcode 找不到本地包或 `DSHLocalRuntime` | 先运行 `prepare` 并检查 `SDK/Package.swift`，确认包产品链接到了当前主 App target。 |
| 链接或冷启动失败 | 检查目标是否为 arm64 真机或 Apple Silicon 模拟器，构建产物是否含 `NodeMobile.framework` 及 SDK 的 Engine 资源包。真机另查签名、设备授权和开发者模式。 |
| 初始化成功但提示无回复 | 看原 RPC 的错误和脱敏后的模型服务状态，检查 HTTPS 基地址、模型 ID、Key 权限和配额。若工具在等待审批，先查看权限请求是否已在 UI 展示。 |
| 工作区越界或重开后无法继续 | 用 `realpath` 重新解析当前目录，核对相同账号作用域、私有运行时目录以及原 `sessionId`。 |

宿主上线前用自身的开发包验收下列流程。已发布的 0.1.0 在独立验证宿主上通过模拟器测试，并在签名 签名 iPhone 上用真实模型服务验证了文本更新、批准后读取工作区文件和冷启动恢复会话。

- [ ] 从锁文件干净安装，验证 SDK 能准备成功，主 App 能在模拟器和签名真机冷启动。
- [ ] 发送文本，观察回合完成前能收到 `agent_message_chunk`。故意使用无权限凭据，确认界面能显示明确的失败状态。
- [ ] 准备无敏感信息的工作区测试文件，检查工具目标和审批选项。验证批准后能读取，以及拒绝时文件内容未返回。
- [ ] 在流式回复和待审批阶段分别点击停止，检查回合结束、审批关闭，之后仍可正常继续。
- [ ] 彻底退出并重开 App，使用原会话 ID 续问上一轮内容。切换到另一个账号，检查原账号的会话、文件和模型凭据是否保持隔离。
