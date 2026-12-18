# DSH iOS Node 运行时

本模块在 Node.js 24.23.0 进程内启动官方 DeepSeek Harness 0.3.0-rc.2。Node 进程部署在宿主 App 启动的嵌入式线程中。Windows 测试机 上的端到端测试直接运行同一入口，测试模型服务由本机 HTTP fixture 提供。iOS 二进制的构建和签名见项目根目录说明。

## 构建和测试

```sh
npm ci --registry https://registry.npmjs.org --ignore-scripts --omit=optional --no-bin-links --no-audit --no-fund
node --test test/*.test.mjs
```

入口参数为 `node main.mjs <ready-file> <bearer-token> <data-directory>`。`ready-file` 和 `data-directory` 使用绝对路径。每次启动使用唯一的 readiness 路径和至少 32 字符的随机 token。运行时原子写入 `{"protocolVersion":1,"port":12345}`，端口由系统分配。初始化参数的工作区路径和私有运行时目录应是两个独立的目录。

Windows 使用官方文件工具改写文件时需要平台 ACL 扩展。iOS 捆绑步骤使用 `--omit=optional`，使用相同的官方工具及 iOS 文件操作路径。

## 宿主协议

所有请求通过 `127.0.0.1` 并携带 `Authorization: Bearer <token>`。`POST /rpc` 接收 `{id,method,params}`，返回 `{id,result}` 或 `{id,error:{code,message}}`。在提交 prompt 前打开 `GET /events`。SSE 中每条 JSON 数据为 `{method,params}`，需回应的事件附带 `id`。

沿用桌面 ACP 调用的宿主，先通过 `/rpc` 初始化工作区和模型，再连接 `GET /acp/output` 和 `POST /acp/input`。App 内装载官方 `dsh-acp`，由它处理会话和审批；HTTP 只搬运 JSON-RPC 帧。 [已有 ACP 客户端接入](../docs/acp-client-ios.md) · [文件工具与 Bash](../docs/execution.md)

| 方法 | 参数与结果 |
|---|---|
| `runtime/info` | 初始化前可用，返回 `protocolVersion`, `nodeVersion`, `mobileVersion`, `platform` |
| `initialize` | `cwd`, `provider`, `model`, `apiKey`, 可选 `baseURL`, `maxTokens`, `approvalRequests`, `capabilities.userQuestions`, `tools`, `acpMcpEndpoints` |
| `session/working-directory/get` | `{sessionId}`，读取或创建会话并返回 `{cwd}` |
| `session/working-directory/set` | `{sessionId,path}`，切换至工作区内的目录并返回 `{cwd}` |
| `session/prompt` | `{sessionId,contentBlocks:[{type:'text',text}]}`，返回 `{messageId}` |
| `session/query` | 参数同 prompt，支持 `/plan <message>` 和 `/plan off` |
| `session/wait` | 等待 `{sessionId}` 的当前调度和本机子智能体结束 |
| `session/cancel` | `{sessionId}`，取消根会话当前运行 |
| `session/status/get` | `{sessionId}`，返回活动根会话的 `{status:'idle'|'running'}`，冷会话需先恢复 |
| `session/list` | 返回 `{sessions}` 中的本机持久会话元数据 |
| `session/resume` | `{sessionId}`，恢复已存根会话，由 DSH 补全中断的末尾事件 |
| `session/history` | `{sessionId,offset?,limit?}`，返回 `{events,nextOffset}`，每次最多 200 条事件 |
| `session/export` | `{sessionId}`，返回 `{archive}`，归档上限 14 MiB |
| `session/import` | `{archive}`，返回 `{sessionId}`，保留原会话 ID，碰撞时返回错误 |
| `host/reply` | `{requestId,result}`，完成待处理的批准、提问或宿主工具调用 |
| `runtime/managed-host-tools/status` | 返回当前可更新工具集的 `{revision}`，首次更新前为 `null` |
| `runtime/managed-host-tools/replace` | `{expectedRevision,revision,tools}`，仅在 `expectedRevision` 仍有效时替换可更新工具集，返回 `{revision}` |
| `runtime/execution-capabilities` | 返回内嵌 Node 版本、随包 Node 程序和当前命令清单 |
| `terminal/run` | `{runId,command,args?,stdin?,workspaceFiles?,timeoutMs?}`，返回 `{stdout,stderr,exitCode,timedOut,cancelled,truncated?}` |
| `terminal/cancel` | `{runId}`，返回 `{cancelled}` |
| `shutdown` | 排空当前运行时，关闭连接和监听端口，删除 readiness 文件 |

`session.assistant-stream` 的文本增量位于 `params.frame.chunk.text`，该增量的 `type` 为 `text-delta`。持久化 `session.event` 的完整助手消息位于 `params.event.data.message.content`。重连后可按序号读取历史。`subagent.started` 和 `subagent.finished` 提供同进程子智能体身份及结束状态。

`approval/request` 的答案为 `{outcome:'allowed-once'|'rejected'|'cancelled'}`。`user-question/ask` 的答案为 `{answers:[{id,selected,custom?}]}` 或 `{cancelled:true}`。`selected` 使用原请求中的标签。计划审核同样通过提问接口返回。

初始化时可登记最多 32 个 `host_` 工具，每项提供 `{name,description,parameters}`。`parameters` 使用 DSH 支持的 object JSON Schema。工具逐次经过 DSH 审批，之后通过 `tool/execute` 发送 `{sessionId,toolName,callId,input}`。宿主以 `{text,isError?}` 回应。待处理请求可在 SSE 重连后再次送达，宿主应按请求事件的 `id` 去重，并在收到 `tool.cancelled` 后取消对应操作。原生权限仍由宿主自己检查。

宿主可在会话保持打开时更新一组独立管理的 `host_` 工具。两个工具集合并最多 32 个，名称互异。更新使用新的 UUID 作为版本，并提交读到的当前版本，避免较早的请求覆盖新配置。该组 `tool/execute` 事件附带 `revision`，宿主按版本匹配处理器。审批发生后如果注册发生变化，旧审批无法启动新工具。Swift 宿主可使用 `DSHHostToolDispatcher.replaceManagedTools` 处理版本同步。

模型路由包括 `deepseek-official`、`openai-compatible`、`anthropic-compatible`、`gemini-compatible` 和 `ethergate`。EtherGate 使用固定 HTTPS 地址 `https://ethergate.cn/v1` 和宿主提供的模型凭据。模型凭据保存在宿主的凭据存储，传入运行时后仅留在内存。

## 归档与终端范围

- 归档使用 `dsh-ios-session` 第 1 版，包含单个根会话的 DSH 事件日志。导入时将当前工作目录绑定到接收设备的工作区。历史对话及上下文可能保留原路径。子会话文件、附件、官方 DSH CLI 的 JSONL 文件和 DeepSeek Chat 在线历史需要其他迁移路径。
- 终端 RPC 运行一次 `cat`、`cut`、`echo`、`grep`、`head`、`ls`、`printf`、`pwd`、`sleep`、`sort`、`tail`、`tr`、`uniq` 或 `wc`。宿主给出字面参数与最多八个工作区内的 UTF-8 文件，运行时复制文件到一次性的内存文件系统。每个文件和 stdin 上限均为 64 KiB。终端可等待 10 至 5000 毫秒。Windows 夹具覆盖全部 14 项命令、路径限制、超时和主动取消。

## 上游

- DeepSeek Harness `dsh-v0.3.0-rc.2`，提交 `3c8592f5417a5cb74e52832ac656260f3a3b58ee`，MIT。 [固定版本源码](https://github.com/deepseek-ai/deepseek-harness/tree/3c8592f5417a5cb74e52832ac656260f3a3b58ee) · [来源校验锁](upstream-lock.json)
- `just-bash` 3.6.2，Apache-2.0，使用 npm 包的浏览器入口。直接和传递依赖的精确版本及摘要位于 `package-lock.json`。[包版本](https://www.npmjs.com/package/just-bash/v/3.6.2)
