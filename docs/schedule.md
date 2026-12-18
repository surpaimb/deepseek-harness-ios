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

宿主还可用 `try await client.submitScheduleObservation(id: task.id, text: observation)` 向当前工作区的启用任务提交观测。官方排程服务把文本作为观测数据随原指令投给目标会话，保留原定触发时间。成功返回表示会话输入与回执均已写入。任务忙碌、未启用、不可访问或观测的 JSON 编码超过 10 MiB 时返回类型化错误。回执写入失败可能发生在会话已接收以后，宿主可先检查会话再决定是否重试。

运行时可在 iOS 授予执行时间时投递任务。App 停止时错过的时点会在重新打开同一账号和工作区后处理。需要精确后台投递时可接入常驻服务。iOS 后台请求可设最早开始时间，由系统决定实际启动时间。 [Apple BackgroundTasks](https://developer.apple.com/documentation/backgroundtasks/bgtaskrequest/earliestbegindate)

SDK 对定时触发在入队前持久化投递意图。重启会按原消息 ID 检查会话日志。输入已落盘时补齐原回执，仍在队列的输入继续由原会话处理。输入尚未落盘时用原 ID 重试。同一会话的周期任务合批时，各任务的回执共享该批次的消息 ID。这里的恢复范围是 SDK 的会话输入与回执。模型或工具调用可能在进程结束前已经发出，其外部效果需要对应服务处理幂等。旧版本未留投递意图的中断记录沿用既有恢复逻辑。

`engine/test/schedule.test.mjs` 覆盖错过触发后回到原工作区、工作区切换隔离、冲突编辑、重启后的回执和移除。`engine/test/schedule-recovery.test.mjs` 覆盖会话和回执分别中断后的恢复。相同归档在 iOS 26.3 与 iPadOS 27.2 模拟器均通过两处写入边界强杀。
