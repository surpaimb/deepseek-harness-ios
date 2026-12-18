# iOS 内嵌 DSH CLI 诊断和 DS Bot 群组预览

## DSH CLI 0.3.0-rc.2

`DSHClient.readOfficialCLIDiagnostic(_:)` 在内嵌 NodeMobile 的独立 Worker 中调用官方 `@deepseek-ai/dsh@0.3.0-rc.2` 安装入口 `runCli`。支持三个宿主诊断。`.version` 和 `.help` 调用上游自身的参数解析，`.headlessDefaults` 调用 `--profile headless --dump-default-config`，使用随包的同版 Base 和 Headless 原始配置层生成 YAML。该 YAML 用于检查上游默认配置。 [Swift API](../Sources/DSHRuntime/DSHOfficialCLI.swift) · [官方入口](https://github.com/deepseek-ai/deepseek-harness/tree/3c8592f5417a5cb74e52832ac656260f3a3b58ee/apps/cli) · [版本与依赖锁](../tooling/official-dsh-cli/package-lock.json)

三个诊断使用固定参数和短期私有目录，运行中禁用网络、子进程和原生加载，诊断退出只影响当前 Worker。 [构建脚本](../scripts/stage-ios-dsh-cli.sh) · [上游归档摘要](../engine/upstream-lock.json)

## 官方 Headless 单次任务

完整配置附带上游 `@deepseek-ai/dsh-headless@0.3.0-rc.2` 的单次任务驱动。构建对固定归档应用一小段补丁，把驱动入口、App 管理的 Agent、输出和取消信号连接起来。任务执行、等待子智能体、会话刷盘、退出码以及 JSON 事件均使用上游驱动。 [随包补丁](../tooling/official-dsh-cli/headless-ios.patch) · [上游 Headless 源码](https://github.com/deepseek-ai/deepseek-harness/tree/3c8592f5417a5cb74e52832ac656260f3a3b58ee/packages/bundle/headless)

验证 App 的「DSH 命令行」可发起单次任务。任务进入独立的 Headless 会话，流式输出和工具审批沿用聊天页，最近的标准输出、诊断输出与退出码可回到命令行面板查看。之后可在原会话中继续输入。宿主通过 `prepareOfficialHeadlessSession()` 先取得会话 ID、建立事件流，再调用 `runOfficialHeadless`，并通过 `cancel(sessionID:)` 停止。会话日志可跨进程续接。 [Swift API](../Sources/DSHRuntime/DSHOfficialCLI.swift)

一次接收一个最多 16 KiB 的文本任务，标准输出和诊断输出合计限 256 KiB，90 秒发出取消。使用宿主选定的模型、工作区、工具和审批配置。桌面 TUI、Web profile、自定义启动补丁、`--add-dir`、权限预设和插件安装仍是桌面入口。 [App Review Guidelines 2.5.2](https://developer.apple.com/app-store/review/guidelines/#software-requirements)

## DS Bot 0.4.7

`DSHBots.planGroupInvite` 对当前账号、工作区和群组的成员调用 Apache-2.0 的 DS Bot `0.4.7` 原始 `room-message.js`。宿主可显示管理员模式、顺序发言、指名成员或明确选择全体对应的收件人和顺序。预览不会提交消息，宿主可用现有 `DSHBots.submit(_:to:)` 逐次提交用户已选定的成员。 [Swift 群聊接口](../Sources/DSHRuntime/DSHBots.swift) · [DS Bot 0.4.7 NPM](https://www.npmjs.com/package/ds-bot/v/0.4.7) · [上游模块与归档摘要](../scripts/stage-ios-ds-bot-routing.sh)

同一归档的原版 `group-search.js` 和 `search-text.js` 用于本机群聊搜索。搜索支持按词匹配、相邻消息和较早结果分页。 [群聊搜索与验收](local-bots.md)

完整 DS Bot Web 插件需要 `sessionController`、`workspaceRegistry`、`connection` 等 DSH Web 服务，还包含外部消息连接器、本机 CLI 和网页适配。这些服务、后台自动发言和外部消息发送未由群组预览开启。持续执行使用现有 DSH 调度与宿主生命周期。 [本机群聊与调度](local-bots.md)

## 构建和验证

`DSH_INCLUDE_OFFICIAL_CLI=1` 与 `DSH_INCLUDE_DS_BOT_ROUTING=1` 供 iOS 引擎分开开启。资源未随包时，相关 Swift 接口返回不可用。依赖下载发生在构建 Mac 上。设置 `DSH_IOS_OFFICIAL_CLI_OFFLINE=1` 和 `DSH_IOS_DS_BOT_OFFLINE=1` 可使用此前已填充的构建缓存。 [引擎资源打包](../scripts/stage-ios-engine.sh)

```sh
cli="$PWD/.artifacts/official-cli-test"
bot="$PWD/.artifacts/ds-bot-routing-test"
scripts/stage-ios-dsh-cli.sh "$cli"
scripts/stage-ios-ds-bot-routing.sh "$bot"
DSH_TEST_OFFICIAL_CLI_BUNDLE="$cli" DSH_TEST_DS_BOT_ROUTING_BUNDLE="$bot" \
  node --test engine/test/offline-compatibility.test.mjs
DSH_INCLUDE_OFFICIAL_CLI=1 bash scripts/stage-ios-engine.sh .artifacts/one-shot-engine
DSH_TEST_OFFICIAL_HEADLESS_ENGINE="$PWD/.artifacts/one-shot-engine" \
  node --test --test-name-pattern='runs the shipped official headless' engine/test/runtime.test.mjs
DSH_COMPATIBILITY_SMOKE=1 scripts/smoke-offline-pnpm-ios.sh <simulator-UDID>
DSH_COMPATIBILITY_SMOKE=1 scripts/smoke-offline-pnpm-ios.sh --device-build
```

DSH `0.3.0-rc.2` 的 CLI 固定诊断和 Headless 单次任务已在 macOS 的嵌入引擎测试中通过，覆盖用户审批、取消和进程重启。基线 DSH `0.2.2-rc.5` 在 iPhone 17e 的 iOS 26.3 模拟器通过 13 项联合验收。CLI 实际返回版本、帮助和 Headless 默认 YAML，并拒绝额外参数。DS Bot 实际验证四种群组预览、外来成员拒绝以及预览后 DSH 会话仍为空。`--device-build` 构建无签名 iPhoneOS arm64，真机运行有待签名和设备。
