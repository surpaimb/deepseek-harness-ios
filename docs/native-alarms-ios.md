# iOS 每周闹钟

`NativeCapabilities` 支持系统 AlarmKit 一次性闹钟和每周重复闹钟。一次性闹钟使用固定日期，重复闹钟按设备当前时区内的小时、分钟和星期运行。创建重复闹钟需要提供一个或多个不同的星期。宿主可以分别读取系统记录的一次性与每周闹钟，并用原始 UUID 取消。[Apple AlarmKit 示例](https://developer.apple.com/documentation/AlarmKit/scheduling-an-alarm-with-alarmkit) · [Fish Pocket 闹钟参考](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/native/ios-native/caps_alarm.m)

宿主在 `Info.plist` 提供 `NSAlarmKitUsageDescription`，在用户主动启用时调用 `requestAlarmAuthorization()`。申请授权和创建闹钟是独立操作。确认界面展示标题、时间及重复日。取得用户确认后调用创建方法。AlarmKit 从 iOS / iPadOS 26 起可用，旧系统的能力状态为 `.unsupported`。[Apple AlarmKit 授权与调度](https://developer.apple.com/documentation/alarmkit/alarmmanager)

```swift
let native = NativeCapabilities()
let schedule = try NativeWeeklyAlarmSchedule(hour: 7, minute: 30, weekdays: [.monday, .thursday])
let id = UUID()
// The host checks authorization and presents the schedule for confirmation first.
try await native.scheduleWeeklyAlarm(id: id, schedule: schedule, title: "工作日闹钟")
let active = try native.scheduledWeeklyAlarms()
// Cancel only after the host confirms the selected alarm with the user.
try native.cancelAlarm(id: id)
```

系统列表按 App 管理。跨账号的宿主应按账号保存闹钟 ID 与标题，在对应界面仅展示该账号关联的系统记录。`scheduledWeeklyAlarms()` 读回时刻和重复日，供宿主在冷启动时核对。原有 `scheduledAlarms()` 继续返回固定日期闹钟。

通用验证 App 的「本机工具 → 工作区闹钟」提供系统授权、创建、列表和取消。`DSHWorkspaceAlarms` 将 AlarmKit UUID 与标题记在宿主的私有目录。创建前写入归属，冷启动后从系统读取实际时刻和重复日。宿主将账号和工作区作为独立作用域传入。取消时同时核对归属、UUID 和上次审阅的标题。

DSH 可调用 `host_workspace_alarms` 列表、创建和取消。审批显示原始参数，每周时间使用设备当地时区。系统授权从宿主界面发起。工具初始化只使用上游支持的 JSON Schema 类型，时间范围、重复日数量和取消归属由 Swift SDK 核对。

## 验证

```sh
swift test --filter NativeAlarmScheduleTests
scripts/smoke-native-alarm-ios.sh <booted-simulator-udid>
bash scripts/smoke-verification-local-js-ios.sh --alarms <simulator-UDID>
```

模拟器脚本使用 XcodeGen 2.49.1 和 iOS 26 以上运行时。iPhone 17e 测试未授权拦截和系统授权，随后创建未来的一次性和重复闹钟，冷启动后从系统读回并取消。iPad Pro 另验证独立工作区看不到已有系统闹钟、不能取消另一个工作区的闹钟，以及标题核对失败后保持原闹钟。脚本清理测试闹钟与夹具 App。

iPhone 17 Pro Max 在通用验证 App 中拒绝并批准 DSH 创建每周闹钟的请求，再通过界面创建一次性闹钟。App 冷启动后找回同一 DSH 会话及两个闹钟，用审批工具读回和取消每周闹钟，并通过界面取消一次性闹钟。设备响铃、锁屏展示和系统设置撤销后的行为待签名真机验证。
