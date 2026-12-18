# 系统剪贴板

`NativeClipboardPasteButton` 使用 iOS/iPadOS 16 起的系统粘贴按钮。用户点按后，宿主收到剪贴板中的第一条纯文本以及校验结果。`NativeClipboardText` 保留原文的空白及 Unicode 字符，支持至多 64 KiB 的 UTF-8 文本。宿主可以把收到的文本加到编辑草稿，发送仍走已有的消息提交入口。 [Apple PasteButton](https://developer.apple.com/documentation/swiftui/pastebutton)

```swift
NativeClipboardPasteButton { result in
    switch result {
    case .success(let text): draft += text.value
    case .failure(let error): validationMessage = error.localizedDescription
    }
}
```

在用户明确选择复制后，用 `try NativeClipboardText(selectedText)` 校验要写入的文本，再调用 `NativeClipboard.copy`。写入使用系统剪贴板，条目停留在本机并由系统在五分钟后移除。iOS/iPadOS 15 宿主可在自身输入框提供系统的标准粘贴菜单。 [Apple UIPasteboard](https://developer.apple.com/documentation/uikit/uipasteboard/)

`NativeClipboardTests` 覆盖 UTF-8 边界和空文本。iOS 测试同时使用独立的临时剪贴板验证实际 UIKit 写入及 Unicode 往返。
