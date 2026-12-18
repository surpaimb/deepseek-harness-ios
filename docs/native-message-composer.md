# 邮件和短信草稿

宿主可以用 `NativeMailDraft` 和 `NativeTextMessageDraft` 组装待编辑的草稿。调用 `NativeMessageComposer` 前可用 `canComposeMail` 与 `canComposeTextMessage` 显示当前设备能否打开对应的系统编辑器。接口判断设备状态后填入收件人和正文。邮件还支持主题、抄送和密送，正文按纯文本交给系统。用户在系统编辑器中检查、编辑、发送或取消。 [Apple Mail 编辑器](https://developer.apple.com/documentation/messageui/mfmailcomposeviewcontroller) · [Apple 短信编辑器](https://developer.apple.com/documentation/messageui/mfmessagecomposeviewcontroller)

```swift
// 用户点按准备邮件后调用。presenter 持有 delegate，并在完成回调中关闭编辑器。
let draft = try NativeMailDraft(to: reviewedRecipients, subject: subject, body: plainText)
let editor = try NativeMessageComposer.makeMailEditor(draft, delegate: delegate)
presenter.present(editor, animated: true)
```

短信使用 `makeTextMessageEditor(_:delegate:)` 和 `MFMessageComposeViewControllerDelegate`。宿主可在普通工具审批界面预览收件人和正文，并让用户从自己的界面打开系统编辑器。

测试使用保留给示例的地址、号码和合成正文，覆盖字段保留、收件人分隔、邮件头换行和 MessageUI 的系统可用性。iPhone 模拟器的三项 XCTest 和无签名 iPhoneOS SDK 构建通过。配置实际账户后的编辑器交互仍待验证。可在 iOS 模拟器运行 `DSHRuntimeNativeTests/NativeMessageComposerTests`，在 macOS 运行 `swift test --filter NativeMessageComposerTests` 检查值类型。
