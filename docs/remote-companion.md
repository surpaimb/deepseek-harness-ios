# 配对远程 ACP 会话

伴随服务运行在用户选定的电脑或服务器。Apple 宿主通过 `DSHRemoteCompanion` 使用同一个 `DSHACPConnection` 接口，可接收消息和工具进度、答复审批、发送 `session/cancel` 并重新连接。手机端的本机模型凭据与伴随服务各自保存。ACP 1 会话方法按运行器握手能力启用。 [ACP v1 协议](https://agentclientprotocol.com/protocol/v1/overview)

## 启动

在伴随服务的电脑上使用 Node.js 24.23.0。选择一个工作区和一个运行器。默认只监听 loopback。跨设备使用时，配置电脑在私有局域网或 VPN 上的监听地址、可达域名和与之匹配的 TLS 证书。配置文件、私钥、运行时状态和配对文件均置于工作区外。

```sh
npm --prefix engine ci
mkdir -m 700 /path/to/private-companion
```

在该私有目录中用权限 `0600` 保存配置。下例使用由伴随电脑持有的 DeepSeek 模型凭据。配置中的路径均为伴随电脑上的路径。

```json
{
  "runner": "dsh",
  "workspace": "/path/to/project",
  "stateDirectory": "/path/to/private-companion/state",
  "listenAddress": "127.0.0.1",
  "publicHost": "localhost",
  "port": 8787,
  "tls": {
    "certFile": "/path/to/private-companion/fullchain.pem",
    "keyFile": "/path/to/private-companion/tls-key.pem"
  },
  "model": {
    "provider": "deepseek-official",
    "model": "deepseek-flash",
    "apiKey": "<由伴随电脑保管的凭据>"
  }
}
```

```sh
node engine/companion.mjs /path/to/private-companion/config.json /path/to/private-companion/offer.json
```

在宿主一侧确认用户选定的电脑和运行器，经可信渠道导入 `offer.json`。配对档案有效期五分钟，仅可使用一次。配对后令牌只用于固定域名、运行器和工作区，最长有效 24 小时。完成配对后销毁配对档案。手机断开连接时，宿主可以保留配对并重新连接。宿主撤销配对调用 `revoke()` 并删除本机 Keychain 中的凭据。电脑端停止服务即可作废令牌和输出流。重启服务时使用新的配对文件；原工作区的 DSH 会话仍可从状态目录恢复。

## Swift 宿主

```swift
let offer = try JSONDecoder().decode(DSHRemotePairingOffer.self, from: selectedOffer)
let companion = try await DSHRemoteCompanion.pair(offer)
let connection = try await companion.openACP()
try await connection.send(.object([
    "jsonrpc": .string("2.0"),
    "id": .integer(1),
    "method": .string("initialize"),
    "params": .object(["protocolVersion": .integer(1)])
]))
```

在网络连接建立后即可消费 `connection.frames`。每条 `session/request_permission` 保留原始 ID 和选项，以便用户决定后返回 ACP 结果。运行器使用伴随服务配置的工作目录；宿主可显示 `companion.pairing.workspace`。可将 `companion.pairing` 编码保存至宿主 Keychain。重新打开连接后，按运行器能力重新握手，并发送 `session/resume` 或 `session/load` 使用已知会话 ID。ACP 响应和断开前尚未接收的事件需按运行器支持情况恢复。含私有 CA 的部署使用系统信任配置，宿主可以传入经用户独立核验的 DER 根证书来限定此连接的信任，Apple 的 ATS 要求仍适用。 [Apple ATS](https://developer.apple.com/documentation/security/preventing-insecure-network-connections)

断流后可调用 `try await companion.reconnectACP()`。SDK 在两秒内仅对打开流时收到的 HTTP 409 进行重试，支持调用方取消。重连成功后重新初始化 ACP，并按运行器支持的方式以已保存的会话 ID 恢复。宿主应在断流时清除旧连接的待审批界面。官方 DSH 对断流时尚未获批的工具请求结束等待，新连接上的工具请求须重新审批。 [ACP 会话恢复](https://agentclientprotocol.com/protocol/v1/session-setup) · [ACP 工具和审批](https://agentclientprotocol.com/protocol/v1/tool-calls)

## 运行器

| 运行器 | 启动条件和已验收范围 |
| --- | --- |
| DeepSeek Harness | 使用本项目锁定的官方 ACP 模块与独立会话目录。已实测 HTTPS 配对、消息流、工具审批、取消、原会话恢复和撤销。 |
| Codex | 验证 `@agentclientprotocol/codex-acp@2.14.1` 和 Codex 0.177.3。在隔离 Debian 客体中完成 HTTPS 配对和 ACP v1 握手。未登录时，真实运行器的会话创建返回 `-32000 Authentication required`。 |
| Claude Code | 验证 `@agentclientprotocol/claude-agent-acp@0.117.1`。在 macOS 隔离进程中通过 HTTPS 配对、ACP v1 握手、创建会话、切换到 Plan 模式、关闭和撤销。模型回复和真实账号待验收。 |

外部适配器将 `runner` 设为 `codex` 或 `claude-code`，并用 `"adapter": {"executable": "/absolute/path/to/adapter", "args": []}` 指定本机入口。需以隔离的操作系统账号或配置运行，预先完成各自登录。伴随服务对这类运行器开放由同一服务进程创建的会话 ID；适配器的真实恢复能力由其 ACP 握手和本机状态决定。外部进程遵从其自身的操作系统权限和工具审批配置。 [Codex ACP 适配器](https://github.com/agentclientprotocol/codex-acp) · [Claude Code ACP 适配器](https://github.com/agentclientprotocol/claude-agent-acp)

要约束可发起对话的会话模式，请设置 `adapter.allowedModes`。Codex 可设为 `["read-only"]`，Claude Code 可设为 `["default", "plan"]`。宿主从当前会话公布的模式中选取获准项，并调用 ACP `session/set_mode`。启用此配置后，提示仅在当前模式符合配置和会话能力时转发。跨连接恢复时，宿主根据适配器重新公布的模式选择。 [ACP 会话模式](https://agentclientprotocol.com/protocol/v1/session-modes)

当前服务按需连接、每个进程一次配对一个宿主。手机发送标准 ACP 文本与控制消息，工作目录、运行命令与连接器由伴随电脑选择。移动网络穿透、进度推送、附件、远程静默长任务，以及已有第三方会话的发现仍待配套。跨物理设备连接和 Codex、Claude Code 登录后的模型流式回复仍待验收。

## 本机验收

```sh
node --test engine/test/companion.test.mjs
```

测试启动一次性 TLS 根证书、仅本次使用的环回端口以及确定性的模型夹具，代理和会话由真实 DSH 模块执行。

Apple 的 Swift 客户端另外执行相同 TLS 服务的端到端配对测试。测试验证系统拒绝未受信的测试根证书，并在夹具中仅为指定根证书和本机域名打开受保护的连接。随后在等待工具审批时断开连接，并验证重连超时与取消、旧连接的迟到批准被拒、会话恢复后重新审批、工具结果流式回读和配对撤销。测试包的本地网络声明限于示例。

```sh
bash scripts/smoke-companion.sh
```

实际适配器的无账号验收使用独立 npm 锁文件。先安装 `engine` 依赖，再运行以下脚本。在 Apple Silicon Mac 提供原生 Lima 2.3.1 可增加 Codex 验收，脚本用不挂载宿主目录的临时 Debian 客体，并在断网命名空间启动 Codex。Claude 通过 macOS 沙盒验证宿主目录访问及网络均被拦截。所有测试均限于会话协议。 [Lima v2.3.1](https://github.com/lima-vm/lima/releases/tag/v2.3.1)

```sh
bash scripts/smoke-companion-adapters.sh
bash scripts/smoke-companion-adapters.sh --codex-via-lima /absolute/path/to/limactl
```
