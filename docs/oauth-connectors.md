# iOS OAuth 连接器

宿主将一个 OAuth 公共客户端配置为 `DSHOAuthConfiguration`，为当前账号保留一个 `DSHOAuthConnector`。配置由宿主选择，包含受信任的发行方、授权端点、令牌端点、可选撤销端点、注册回调、范围以及可选资源地址。OAuth 请求采用授权码、PKCE S256 和随机状态，回调同时检查完整回调地址、状态、发行方与时效。配置默认要求 OAuth 发行方参数。服务端未实现该参数时，为每个发行方配置独立注册的回调地址，再关闭该要求。 [OAuth 原生 App](https://www.rfc-editor.org/rfc/rfc8252.html) · [PKCE](https://www.rfc-editor.org/rfc/rfc7636.html) · [发行方身份](https://www.rfc-editor.org/rfc/rfc9207.html)

## 宿主接入

1. 在提供方注册公共客户端、回调地址、最小范围和资源。宿主启用 `ASWebAuthenticationSession` 时提供窗口锚点。反向域名私有 scheme 加入宿主的 URL Types。HTTPS 回调需要已配置关联域，使用 iOS 17.4 或 macOS 14.4 及更新系统。 [Apple 系统授权会话](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession) · [Apple 回调匹配](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/callback)
2. 调用 `DSHOAuthWebAuthentication.authorize(_:presentation:)`。已有自己的授权界面时，可调用 `beginAuthorization()`、打开返回 URL，再将回调和请求 ID 交给 `completeAuthorization(_:callback:)`。
3. 对 MCP，把服务的精确 HTTPS 地址设为 `resource`。宿主用 `DSHClient.updateACPMCPEndpoints` 设置用户已批准的服务，再打开 ACP 并将 `connector.acpMCPServer(named:)` 生成的项放入 `session/new` 或 `session/resume` 的 `mcpServers`。已连接的服务使用最近一次建立连接时的访问令牌。刷新后关闭旧 ACP 连接，以新声明恢复会话。 [MCP 授权](https://modelcontextprotocol.io/specification/2025-11-25/basic/authorization) · [资源指示参数](https://www.rfc-editor.org/rfc/rfc8707.html)

```swift
let connector = try DSHOAuthConnector(
    configuration: configuration,
    hostBundleID: hostBundleID,
    accountID: accountID
)
let auth = DSHOAuthWebAuthentication()
try await auth.authorize(connector, presentation: windowProvider)
try await client.updateACPMCPEndpoints(approvedEndpoints)
let server = try await connector.acpMCPServer(named: "workspace")
```

范围、到期及可刷新状态可由 `grant()` 读取。已到期且存在刷新令牌时，创建请求头会刷新令牌。服务先行拒绝未到期的令牌时，宿主可调用 `refresh()`。刷新后的令牌组即时写入宿主的设备专用 Keychain，键按宿主、账号、连接器和 OAuth 配置区分。令牌交换与撤销只向预先配置的 HTTPS 端点发起，并拒绝重定向。ACP 服务器声明应由宿主持有，日志和模型消息只使用连接器名称及授权状态。

## 导入桌面 MCP 配置

通过 `DSHClient.previewMCPConfiguration(from:format:)`，宿主可在本机预览用户选取的 Codex `config.toml` 或 Claude Code `.claude.json`。输入为不超过 2 MiB 的 UTF-8 内容。Claude Code 项目级条目带原项目标识，供宿主在确认界面区分同名项。预览不会创建连接或批准地址。旧 SSE、桌面 stdio、禁用项、其他 Codex 环境和需要手动配置的地址各有状态。

```swift
let candidates = try await client.previewMCPConfiguration(from: selectedFileData, format: .codex)
let available = candidates.filter { $0.status == .available }
// The host asks the user which available candidates to approve.
let endpoints = approvedCandidates.compactMap(\.endpoint)
let servers = approvedCandidates.compactMap { $0.acpMCPServer() }
try await client.updateACPMCPEndpoints(previouslyApprovedEndpoints + endpoints)
```

将选中的 `servers` 加入新打开的 ACP 连接的 `session/new` 或 `session/resume`。重复出现的同名配置可能属于不同项目，宿主选择当前会话使用的条目。含模板变量、URL 用户信息或片段的地址会被拒绝，含查询参数的地址需在设备上手动配置。路径可能含服务分配的私密标识，日志只记录名称和状态。请求头、OAuth 令牌和命令环境由用户在宿主侧重新授权或配置。撤销时宿主更新完整的地址白名单，旧 ACP 连接随之关闭。

## 断开和撤销

在 `disconnect` 的回调中撤下该服务地址并关闭当前 ACP 中继。连接器先把本地凭据标为撤销中，再调用回调并撤销刷新令牌和访问令牌。网络失败时本地授权保持阻断，可重试。提供方缺少撤销端点时，宿主可明确选择 `forget` 清除本机记录，再根据提供方的授权管理流程处理远端授权。 [OAuth 撤销协议](https://www.rfc-editor.org/rfc/rfc7009.html)

```swift
try await connector.disconnect {
    try await client.updateACPMCPEndpoints(remainingApprovedEndpoints)
}
```

## 验收范围

```sh
swift test --filter ConnectorTests
DSH_OAUTH_E2E=1 node --test --test-name-pattern='Swift OAuth connector' engine/test/acp-http.test.mjs
```

macOS 测试覆盖 PKCE、回调拒绝、令牌轮换、按范围使用、关闭期间拒绝调用及撤销重试。独立 HTTPS 集成夹具为 Swift 客户端发放一次性授权码并校验 PKCE，随后通过官方 DSH ACP 执行一次经审批的 MCP 工具调用。关闭中继后撤销了两类令牌。再次允许 MCP 地址时，旧访问令牌仍被资源服务拒绝。iPhoneOS arm64 构建通过。

固定配置接入支持已注册的 OAuth 公共客户端。动态客户端注册、通过远端元数据自动发现连接器、真实提供方登录及 Bot 共用面板需要按产品和服务另行接入。
