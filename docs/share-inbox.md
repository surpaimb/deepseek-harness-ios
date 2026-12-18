# 分享扩展收件箱

分享扩展在用户确认后将文字、网页链接和文件写入 App Group 收件箱。宿主可以用选中的文字和链接生成可编辑的会话草稿，也可以把选定附件复制到工作区。网页链接按纯文本复制，文件按原始字节复制。

`DSHShareCapture.capture(from:)` 处理系统提供的 `NSItemProvider`。它在资源临时地址失效前读取文件，支持文件制品和经系统提供的文件 URL。每次分享至多八项，单文件至多 8 MiB，每条记录至多 16 MiB。 [Apple 临时文件制品接口](https://developer.apple.com/documentation/foundation/nsitemprovider/loadfilerepresentation%28fortypeidentifier%3Acompletionhandler%3A%29)

`DSHShareInbox.availability(appGroup:)` 由宿主用于显示入口可用性。`append` 原子写入一整条记录，`list` 读取摘要，`open` 读取所选记录，`copyAttachment` 通过 `DSHWorkspace` 写入指定的相对路径，`remove` 删除所选记录。复制使用工作区的保护规则并保留同名旧文件。

完整验证 App 提供「本机工具 → 分享收件箱」。从其他 App 存入后，先选取文字和链接，文件可按条复制到当前工作区，再整理成可编辑草稿。用户可把草稿加入主输入框，或选择已建立的 Bot 私聊或群组成员并发送。Bot 选择沿用当前客户端的会话切换和工具审批。已复制的原始文件可在工作区 `shared/` 找到，收件箱的移除操作只删除选中的收件记录。

## 会话和 Bot 草稿

`promptDraft(from:selecting:)` 返回当前记录里明确选中的文字与链接，按选择顺序用空行分隔。宿主可把结果放进原有的编辑框。文件经选择和复制后，可以在草稿中引用实际工作区路径。

```swift
let draft = try await inbox.promptDraft(from: entryID, selecting: selectedAttachmentIDs)
// 在宿主编辑框中显示 draft，由用户确认内容、模型和目的地。
```

用户提交后，宿主可选择普通会话、Bot 私聊或群组中的指定成员。三个入口共用当前宿主已经激活的账号和工作区，沿用原有的工具审批。Bot 私聊与群组使用各自的会话。 [Bot 路由](local-bots.md)

```swift
switch selectedDestination {
case .session(let sessionID):
    try await client.prompt(editedDraft, sessionID: sessionID)
case .bot(let botID):
    try await bots.submit(editedDraft, to: .direct(bot: botID))
case .group(let groupID, let botID):
    try await bots.submit(editedDraft, to: .group(group: groupID, member: botID))
}
```

## 宿主配置

为宿主与 Share Extension 配置同一已注册的 App Group，给各产品配置对应的 App Group。示例 [ShareGroup.entitlements](../Examples/ShareInboxSmoke/ShareGroup.entitlements) 和 [项目配置](../Examples/ShareInboxSmoke/project.yml) 使用模拟器夹具标识。设备签名时替换成产品自己的组标识和包标识，由同一团队签发能使用该组的两个目标。Share Extension 展示接收按钮，通过 `NSExtensionContext` 获取系统选择的附件。 [Apple App Groups](https://developer.apple.com/documentation/xcode/configuring-app-groups) · [Apple 分享扩展激活规则](https://developer.apple.com/library/archive/documentation/General/Reference/InfoPlistKeyReference/Articles/AppExtensionKeys.html)

验证 App 由 `project.full.yml` 嵌入 Share Extension。该扩展通过 `DSHShareAppGroup` 读取自己的组标识 `group.dev.dshruntime.verification.share-inbox`。宿主另外保有 Mini App Widget 的组标识，两种扩展各使用自己的组。 [完整项目配置](../Examples/VerificationApp/project.share-inbox.yml)

## 复现与验收

将 XcodeGen 加入 PATH 后运行。

```sh
bash scripts/smoke-share-inbox-ios.sh <simulator-UDID>
bash scripts/smoke-share-inbox-ios.sh <simulator-UDID> --system-sheet
bash scripts/smoke-share-inbox-ios.sh --build-only
bash scripts/smoke-verification-share-ios.sh <simulator-UDID> <完整验证App路径>
```

iPhone 17 Pro Max 的 iOS 26.3.1 模拟器通过十二项检查，覆盖 App Group、文字与链接、文件制品与文件 URL、选定工作区复制、同名文件保留、移除，以及草稿顺序和错误选择拦截。

独立示例通过系统分享面板启动扩展。取消后保留原收件箱，确认后可打开含原始链接的可编辑草稿。

完整验证 App 在 iPhone 17 Pro Max 模拟器通过系统分享、草稿编辑和投递测试。通过本机模型夹具验证普通会话发送、Bot 私聊收到编辑后的内容，以及指定群成员回复。另经同一系统面板保存测试文件，复制到工作区后逐字节比对。App 和两个扩展通过 arm64 iPhoneOS 无签名构建。外部模型和签名真机仍待验收。
