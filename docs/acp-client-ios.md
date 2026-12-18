# 已有 ACP 客户端接入 iOS

已有桌面客户端可保留 ACP 消息处理，把原来的标准输入输出替换为 Swift 连接。先用 `initialize` 探测实际能力，避免假设不同版本或平台支持相同操作。0.3.x 的 npm 宿主直接使用 [AppACP](../Examples/Quickstart/AppACP.swift) 或 [Swift 接入指南](ios-integration.md)。下方为从源码集成时的接口。

`session/update` 发送文本增量和工具状态。`session/request_permission` 要求宿主转交用户选择，允许和拒绝选项的 ID 以当次请求为准。

宿主恢复会话时传递原 ID 和创建时的工作目录。官方 ACP 的恢复响应含配置选项，界面如需重显此前消息可使用宿主历史记录或本包的 `session/history`。

## iOS 接线

1. 为当前 App 账号和项目分配私有工作区及单独的会话数据目录。调用 `DSHEmbeddedRuntime.start()` 后，用 `DSHClient.initialize` 注入工作区和模型。
2. 调用 `client.openACP()`。把已有 ACP 客户端的写入和读取分别绑定到 `connection.send(_:)` 和 `connection.frames`。保留已有的 JSON-RPC ID、事件处理和审批策略。
3. 发送 ACP `initialize` 协议版本 1，并按返回的能力和配置选项启用相应操作。会话 `cwd` 使用 Swift 提供的工作区绝对路径。关闭连接后可重连并按原 ID 恢复。

```swift
let workspace = try DSHWorkspace(id: projectWorkspaceID)
let client = try await embeddedRuntime.start()
try await client.initialize(workspace: workspace.rootURL, model: accountModel)
let connection = try await client.openACP()
try await connection.send(.object([
    "jsonrpc": .string("2.0"),
    "id": .integer(1),
    "method": .string("initialize"),
    "params": .object(["protocolVersion": .integer(1), "clientCapabilities": .object([:])])
]))
for try await frame in connection.frames {
    try await handleACPFrame(frame, using: connection)
}
```

Swift 封装下方是 `GET /acp/output`（NDJSON 输出流）和 `POST /acp/input`（单条 ACP 消息）。两个路径都使用 App 本地 loopback 端口和启动时生成的 Bearer 令牌。同一运行时一次打开一个 ACP 输出流；Swift 将输出流返回的连接 ID 随输入发送。工作区之外的目录会收到标准 JSON-RPC 参数错误。

## 执行、审批和验证

- iOS 装载官方 `dsh-acp`、智能体、文件工具和 Bash 工具。平台层提供 App 工作区、会话存储和进程内 Bash 后端。iOS 通过官方 ACP 逐次审批回传给宿主，宿主在该接口上接入已有的决策逻辑。
- Bash 支持工作区内的文本与文件命令、常用管道和重定向。桌面原生二进制、系统 PTY 和任意 stdio 命令需要外部服务。随包审核的 MCP 程序可用 [Worker 传输](bundled-mcp-stdio-ios.md)。

## HTTPS MCP 授权与撤销

宿主用 `acpMCPEndpoints` 配置可信的完整 HTTPS URL。ACP `session/new` 和 `session/resume` 传入该地址的 HTTP MCP 声明及宿主提供的认证头。工具发现与调用使用官方 DSH MCP 客户端，经 App 本机受保护的转发地址发送到精确匹配的 HTTPS 端点。转发验证 TLS 证书并拒绝重定向。每次模型工具调用继续触发 ACP 审批。

调用 `client.updateACPMCPEndpoints([approvedURL])` 替换授权，传 `[]` 撤销全部端点。更改会关闭当前 ACP 连接、中止运行时正在等待的 MCP 传输，并禁止旧连接提交请求。宿主随后重新 `openACP()`，以原会话 ID 传入当时获准的服务器恢复会话。已经发送到远端的请求以远端系统的执行记录为准。连接器登录和凭据轮换由宿主管理。

本机测试以一次性证书启动 TLS 夹具，验证证书信任、重定向拒绝、审批后的工具调用、等待中撤销和原会话恢复。执行 `node --test engine/test/acp-http.test.mjs engine/test/acp-mcp.test.mjs`。TLS 夹具使用 OpenSSL 生成仅供该次测试使用的证书。
- 图片能力按握手结果、宿主配置及模型支持启用。[图片与会话输入](conversation-input.md)
