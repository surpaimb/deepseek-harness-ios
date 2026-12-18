# Telegram Bot 接入

`DSHTelegramBot` 为 iOS 宿主把 Telegram 文本消息接入现有 `DSHBots`。一个绑定指定 Telegram chat ID、可选 topic ID、允许发言的用户 ID 和专用本机 Bot。宿主决定从哪条消息启动 DSH，以及是否把已完成的答复发回原消息。DSH 的工具审批仍由宿主通过原来的事件流处理。

## 宿主接入

在自己的 Telegram Bot 中取得令牌，使用宿主的 Keychain 服务保存。为每个外部会话创建单独的本机 Bot，并为当前账号和工作区保留一个适配器实例。生产接口固定在 `https://api.telegram.org`。Telegram 对同一 Bot 的轮询与 webhook 接收互斥，群组实际下发给 Bot 的消息取决于 Telegram 的隐私设置。 [Telegram Bot API](https://core.telegram.org/bots/api#getupdates) · [群组隐私设置](https://core.telegram.org/bots/features#privacy-mode)

在验证 App 的「本机 Bot」中创建专用 Bot，再从「外部渠道」打开 Telegram。选择该 Bot，输入令牌与会话、主题和允许的发件人，然后点右上角收取。每条消息有独立的收录及回复确认，可从收件箱打开本机会话处理 DSH 工具审批。令牌仅保存在当前连接的内存中。重新输入同一绑定后，可以继续处理保存的收件箱。

```swift
let bot = try await routes.createBot(name: "Telegram 项目组")
let binding = try DSHTelegramBot.Binding(
    chatID: selectedChatID, threadID: selectedTopicID,
    allowedSenderIDs: permittedTelegramUserIDs, localBotID: bot.id
)
let telegram = try DSHTelegramBot(
    client: client, bots: routes, token: tokenReadFromKeychain, bindings: [binding],
    privateDirectory: privateDirectory, accountID: activeAccountID, workspaceID: activeWorkspaceID
)

let inbox = try await telegram.poll()
if let submission = try await telegram.submit(updateID: selectedUpdateID, confirm: confirmImport) {
    // Show the corresponding session and serve its normal DSH approval events.
    let sent = try await telegram.sendReply(updateID: selectedUpdateID, confirm: confirmTelegramReply)
}
```

收录确认接收固定的会话、发件人和正文。外发确认接收原消息锚点与已完成 DSH 回合的确切答复。实际请求将纯文本送回原 chat 和 topic，并引用原消息。宿主应在确认页展示这几项信息。单条收录或外发的 UTF-8 文本上限为 4 KiB。 [Telegram sendMessage](https://core.telegram.org/bots/api#sendmessage)

一次 `poll` 在前台等待最多 25 秒。私有收件箱最多保留 32 项，并在上送新 offset 前原子保存。适配器允许配置好的私聊、群组和主题中的纯文本更新，按 chat、topic、发件人及本机路由进行核对。投递结果无法确定时，状态保留为 `deliveryUncertain`，供用户核对原会话并通过 `discard` 清除本地记录。HTTP 重定向由传输层阻止，诊断错误仅返回状态信息。

## 验收

```sh
node scripts/smoke-telegram-bot.mjs
```

验收连接本机 Telegram 协议夹具、真实官方 DSH 运行时和合成模型。夹具验证收件箱和游标恢复、会话与发件人过滤、收录拒绝、原 DSH 工具审批、同一回合回复的独立外发审批、连续发言隔离、重定向拦截及结果不确定时保留待办。验证 App 的 Telegram 界面通过 arm64 iPhoneOS SDK 类型检查。
