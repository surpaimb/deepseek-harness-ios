# 本机 Bot 私聊和群组

`DSHBots` 为当前宿主账号和工作区保留本机 Bot、群组及其 DSH 根会话路由。每个 Bot 有独立私聊会话。同一个 Bot 在不同群组使用独立的会话。宿主应为当前账号和工作区保留一个路由器实例，并把记录目录放在模型可访问的工作区外。路由器使用宿主已初始化的 DSH 客户端、模型、工作区和权限策略。

## 接入

```swift
let routes = try DSHBots(client: client, privateDirectory: privateDirectory, accountID: accountScope, workspaceID: workspaceID)
let planner = try await routes.createBot(name: "计划")
let reviewer = try await routes.createBot(name: "复核")
let group = try await routes.createGroup(name: "本机项目", members: [planner.id, reviewer.id])

let submission = try await routes.submit(
    "复核前面的结论",
    to: .group(group: group.id, member: reviewer.id)
)
```

私聊使用 `.direct(bot:)`。群组每次由用户明确选择一个成员。宿主用原有的 DSH 事件流和 `submission.sessionID` 展示消息与工具请求，并按用户选择回复审批。调用 `collect(group:)` 将完成的成员回复写入共享记录。之后选择另一成员时，提示携带最近至多 12 轮群聊，历史正文总计至多 12 KiB，单条输入及保存的回复正文各至多 4 KiB。共享内容由用户文本和成员的可见文本回复组成。工具回执及各成员的私聊历史留在对应 DSH 会话中。

`pendingMember(group:)` 用于恢复宿主的等待界面。收集操作使用持久化的 DSH 消息 ID，在重开引擎后即可查询已完成的回复。遇到未完成的轮次，宿主可以先取消相应 DSH 会话的运行，待空闲后调用 `clearPendingTurn(group:)`；发出新请求需要用户重新选择并提交。一个群组同一时刻处理一个成员的输入。

`open(_:)` 可创建或恢复已链接的会话，并返回稳定的会话 ID。宿主可以将它作为 `createSchedule(..., sessionID:)` 的目标。计划任务仍由共享运行时的调度接口管理，调度输出保存在目标 DSH 会话里。

## 群聊记录搜索

完整构建随包提供 DS Bot 0.4.7 的原版 `group-search.js` 和 `search-text.js`。通用 App 在群组详情显示搜索图标。输入关键词后提交，结果按最近消息排列，点开可查看前后相邻消息。SDK 宿主可调用 `groupSearchAvailable()` 判断资源是否可用，经 `searchGroupTranscript(group:query:before:)` 获取每页最多 20 条结果，以 `nextBefore` 读取较早结果。

搜索仅使用当前账号、工作区和选中群组已完成并收录的文字。群组在 App 私有目录保留最近最多 64 轮、正文合计最多 32 KiB。已有存档可直接搜索其中保留的记录。提交给模型的共享历史仍按最近最多 12 轮和 12 KiB 截取。搜索通过内嵌运行时本机回环完成，选中的群组记录不会生成新的 DSH 消息。私聊、待审批工具请求以及其他群组保持各自范围。 [上游归档和文件摘要](../scripts/stage-ios-ds-bot-routing.sh) · [群聊搜索 Swift API](../Sources/DSHRuntime/DSHBots.swift)

## 验收

```sh
swift test --filter BotRoutingTests
node scripts/smoke-bot-routing.mjs
```

Swift 宿主经本机 HTTP 接通官方 DSH，并使用合成模型服务。验收覆盖私聊与群组成员会话隔离、组内上下文交接、账号和工作区隔离、用户拒绝群组工具审批，以及关闭并重启引擎后将已完成回复收集到原群组。搜索另外验证真实 DSH 群聊的相邻消息、重开后查找、较早的可搜索记录仍遵守跨成员上下文上限，以及搜索前后的 DSH 会话历史一致。单独的随包原版 Node 测试覆盖 20 条分页和越界拒绝，群聊搜索 SwiftUI 入口通过 iOS Simulator SDK 类型检查。

外部消息平台、中继配送和群组管理界面由具体宿主接入。该模块使用显式成员选择和现有 DSH 审批流程。
