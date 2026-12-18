# 日历、提醒事项和内置浏览器

## EventKit

原生宿主预览用户要创建、修改或删除的内容并取得确认，再调用 Swift 接口。`createCalendarEvent` 写入用户的默认日历。iOS 17 起可用 `.calendarWrite` 和 `NSCalendarsWriteOnlyAccessUsageDescription` 请求仅写入权限。读取事件、编辑和删除已选非重复事件需要 `.calendar` 的完全访问及 `NSCalendarsFullAccessUsageDescription`，也适用于 App 自己创建的事件。iOS 15 至 16 使用 `NSCalendarsUsageDescription` 和系统提供的完全访问。 [Apple EventKit 授权](https://developer.apple.com/documentation/EventKit/accessing-the-event-store)

`createReminder`、`updateReminder`、`setReminderCompletion` 和 `removeReminder` 使用 `.remindersWrite`。提醒事项需要系统完全访问。iOS 17 起提供 `NSRemindersFullAccessUsageDescription`，iOS 15 至 16 提供 `NSRemindersUsageDescription`。新提醒写入默认列表，后续操作使用宿主已选择的提醒标识。 [Apple 创建事件与提醒事项](https://developer.apple.com/documentation/eventkit/creating-events-and-reminders)

## WebKit

宿主通过 `NativeBrowser.open(allowedOrigins:)` 提供用户批准的 HTTPS 或 HTTP 回环来源，将 `contentView` 放入自身界面。`navigate(to:)`、`goBack()` 和 `goForward()` 提供导航。`readPage(maxCharacters:maxLinks:)` 在 WebKit 隔离世界中返回有上限的可见正文和链接信息。宿主自己决定是否将这份页面摘要用于后续操作。 [Apple WKWebView](https://developer.apple.com/documentation/webkit/wkwebview) · [页面脚本隔离](https://developer.apple.com/documentation/webkit/wkwebview/callasyncjavascript%28_%3Aarguments%3Ain%3Acontentworld%3A%29)

该浏览器使用临时网站数据存储，按精确来源过滤资源和导航。认证挑战仅允许 WebKit 处理服务器证书。页面通过 Swift 接口返回受限文本及链接元数据，可独立于模型服务使用。

### 交互控件

宿主可用 `interact(_:elementID:approve:)` 填写普通文本框，或按下 `type="button"` 的可见按钮。审批闭包收到当前页面 URL、控件 ID、名称及具体操作。宿主向用户展示这份预览，用户同意后才执行。进入其他页面、替换控件或修改控件名称会使当前操作失效。文本通过 WebKit 参数传递。密码输入和提交按钮超出此接口的控件范围。 [页面脚本隔离](https://developer.apple.com/documentation/webkit/wkwebview/callasyncjavascript%28_%3Aarguments%3Ain%3Acontentworld%3A%29)

```swift
try await browser.interact(.fillText(userText), elementID: selectedID) { preview in
    try await presentUserApproval(preview)
}
```

## 复现与结果

使用一台可丢弃的模拟器，写入的日历和提醒事项均为合成数据。脚本为测试 App 临时配置权限并在结束时卸载。执行命令前将 XcodeGen 加入 PATH。

```sh
bash scripts/smoke-native-permissions-ios.sh <disposable-simulator-UDID> --actions-fixture
```

- iOS 26.3.1 iPhone 模拟器通过日历创建、修改、删除，提醒事项创建、修改、完成、删除，以及两者撤销权限后的拒绝。授权阶段使用系统完全访问。
- WebKit 回环实测通过前进、后退、正文与链接读取、快照上限、直接拒绝及跨来源重定向拦截。第二个端口只收到无过滤 WebView 的对照请求，未收到被拦截的图片和导航请求。
- iPhone 17 Pro Max 模拟器的浏览器回环测试通过 15 项检查。新增检查覆盖审批预览、拒绝后页面无改动、批准后填写中文与表情、按钮动作、拦截密码框与提交按钮，以及审批期间页面切换。独立端口只收到对照请求。
- Swift 包通过 iPhoneOS arm64 和 macOS 构建。iOS 真机仅写入日历权限的系统弹窗、实际账户同步和宿主界面待验收。
