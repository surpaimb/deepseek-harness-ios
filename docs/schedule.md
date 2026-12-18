# 会话调度

`DSHClient` 通过官方 DSH Scheduler 和 JSON 存储后端把任务交付给当前工作区已有的根会话。调度策略支持延时、绝对时间、固定间隔、每日、每周、Cron 和 RRULE。每日、每周和 Cron 使用显式 IANA 时区。调度文件按运行时账号范围和工作区分开存放。

```swift
let task = try await client.createSchedule(
    title: "整理本周工作区笔记",
    prompt: "汇总本工作区中已经授权读取的笔记。",
    timing: .weekly(time: "17:00:00", timeZone: "Asia/Shanghai", weekdays: [5]),
    sessionID: existingSessionID
)
let updated = try await client.updateSchedule(
    id: task.id, change: .init(active: false), expectedUpdatedAt: task.updatedAt
)
```

宿主可读取任务列表和投递历史，修改或暂停任务，提前手动运行，或移除任务。`schedule.changed` 通知适合用来刷新任务列表。编辑可带上最后读到的 `updatedAt`，避免覆盖其他窗口的变更。投递回执表示 DSH 已持久化接收输入，模型回复或工具审批仍通过原会话事件处理。

运行时可在 iOS 授予执行时间时配送任务。App 未运行时，重新打开同一个账号和工作区后，官方调度器处理错过的时点。官方调度器先持久化会话输入，再保存投递回执。在两次写入之间强制结束进程，重开后可能重复投递。需要精确后台投递时要使用具备持续运行条件的服务。iOS 后台请求可设最早开始时间，由系统决定实际启动时间。 [Apple BackgroundTasks](https://developer.apple.com/documentation/backgroundtasks/bgtaskrequest/earliestbegindate)

`engine/test/schedule.test.mjs` 覆盖离线错过后回到原工作区投递一次、工作区切换隔离、冲突编辑、重启后的回执和移除。iPad 验证宿主用相同 Swift API 实测定时投递和读取回执。
