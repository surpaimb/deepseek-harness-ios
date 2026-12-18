# iOS 随包 stdio MCP

宿主可把经过审查的 MCP JavaScript 程序随 App 发布。用户批准程序后，官方 DSH ACP 在对应 Agent 的作用域内用官方 MCP Client 2.2.0 启动连接。Node Worker 的 stdin/stdout 传输逐行 JSON-RPC，服务端使用原版 MCP Server 2.2.0 的 `StdioServerTransport`。只替换固定版 `@deepseek-ai/dsh-mcp-client@0.3.0-rc.2` 中的 stdio 工厂，官方的握手、工具发现、结果、会话和工具审批仍使用原版实现。 [MCP stdio 协议](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#stdio) · [DSH 原版工厂](https://github.com/deepseek-ai/deepseek-harness/blob/3c8592f5417a5cb74e52832ac656260f3a3b58ee/packages/mcp/mcp-client/src/transport.ts) · [MCP Server SDK 2.2.0](https://www.npmjs.com/package/@modelcontextprotocol/server/v/2.2.0)

随包示例 `text-tools` 对用户提供的文本返回行数、词数、Unicode 码点数和 UTF-8 字节数。它不会读取工作区或接收模型凭据。传输每行最多 64 KiB，最多同时启动 4 个 Worker，取消批准会关闭已有 ACP 连接及其 Worker。程序从固定清单读取，经 SHA-256 校验，Worker 的程序模块只可导入随包 SDK 和 Zod。Worker 无应用提供的环境变量和命令参数，且限制文件访问、网络、子进程和原生加载。只有宿主批准的固定 ID 可以进入原版 ACP 会话，桌面程序路径不能运行。iOS 的随包 MCP Worker 关闭 Node 的未托管描述符自动扫描，避免退出时触发 `EXC_GUARD`。程序 I/O 仍由虚拟 stdio 和原有 Worker 限制处理。 [随包程序清单](../tooling/bundled-mcp/catalog.json) · [Worker 桥接](../engine/execution/bundled-mcp.mjs)

## Swift 宿主

使用 `bundledACPMCPPrograms()` 得到当前资源及其授权状态。用户确认后调用 `updateBundledACPMCPPrograms(_:)` 传入完整批准清单。然后重新打开 ACP，使用程序的 `acpMCPServer(named:)` 生成声明，放入 `session/new` 或 `session/resume` 的 `mcpServers`。原有远程 HTTPS MCP 授权使用自己的列表，两者可同时随会话配置。撤销本机程序时传空数组，并用剩余批准的服务器恢复会话。

没有 Swift 封装的宿主可调用 `runtime/acp-mcp/bundled/info` 读取目录，通过 `runtime/acp-mcp/bundled/update` 提交 `{ "ids": ["text-tools"] }`。标准 ACP stdio 声明使用 `command: "/dsh-bundled-mcp/text-tools"`，以及空的 `args` 和 `env`。此命令标记由运行时解析，实际 Worker 入口从已签名 App 的固定资源读取。

## 构建与验证

在构建 Mac 上使用 Node 24.23.0。启用 `DSH_INCLUDE_BUNDLED_MCP_STDIO=1` 后，构建验证官方 Server SDK 的 SHA-512、原版 DSH stdio 工厂文件的 SHA-256 和工具入口的 SHA-256，保留 SDK 依赖和 MIT 许可证。MCP Core 使用候选引擎锁定的 Zod。npm 路径为 4.6.7，pnpm 路径为 4.6.6。`DSH_BUNDLED_MCP_OFFLINE=1` 使用已有归档缓存。 [打包脚本](../scripts/stage-ios-bundled-mcp.mjs)

```sh
mkdir -p .artifacts/bundled-mcp-check
DSH_INCLUDE_BUNDLED_MCP_STDIO=1 \
  scripts/stage-ios-engine.sh "$PWD/.artifacts/bundled-mcp-check/Engine"
DSH_TEST_BUNDLED_MCP_ENGINE="$PWD/.artifacts/bundled-mcp-check/Engine" \
  node --test engine/test/acp-mcp.test.mjs engine/test/acp-http.test.mjs
```

回环测试启动真正的 DSH Engine 和合成模型，走官方 ACP 接入及用户工具审批，读取实际 Worker 返回的 Unicode 统计。测试覆盖默认禁用、拒绝任意命令和附加参数、批准后调用、等待审批时撤销、旧连接失效和原会话恢复。该验收无需外部模型或远程 MCP 服务。

使用包含 iOS Worker 修复的本地归档，在模拟器启动独立 Swift 宿主。

```sh
DSH_INCLUDE_BUNDLED_MCP_STDIO=1 scripts/package-ios-runtime.sh "$FIXED_SDK_TGZ"
scripts/smoke-example-distribution-ios.sh --bundled-mcp "$SIMULATOR_UDID" "$FIXED_SDK_TGZ"
```

探针检查程序默认未授权、拒绝和批准的每次工具调用、真实 Worker 返回的行数和 Unicode 统计，以及撤销后对旧连接返回 HTTP 409。新连接能恢复原会话，重新授权可启动新的 Worker。[运行时验证步骤](dsh-0.3-ios-verification.md)
