# 导入 DeepSeek 聊天历史

## 通用验证 App

连接本机会话后，打开「本机工具」中的「导入 DeepSeek 历史」，从系统 Files 选择导出文件。点按「导入当前分支」可直接导入 ZIP 或旧版 JSON。DeepSeek v3 ZIP 还可选择「预览其他分支」，查看对话标题、当前分支和其他分支的摘要。勾选所需分支后，点按底部的「导入所选分支」。结果区显示新增和已存在的会话，可点按打开。 [Apple 系统文件选择器](https://developer.apple.com/documentation/swiftui/view/fileimporter%28ispresented%3Aallowedcontenttypes%3Aoncompletion%3A%29?language=objc)

## Swift 接入

宿主可从系统文件选择器读取用户选定的 DeepSeek 导出，调用 `DSHClient.importDeepSeekHistory(from:)` 写入已初始化的工作区。结果返回会话 ID、标题、是否已导入、附件引用数（`fileReferences`）、此次保存的图片引用数（`storedImages`）和未转换的片段数。宿主可通过 `resume(sessionID:)` 或官方 ACP `session/resume` 继续会话。

```swift
let result = try await client.importDeepSeekHistory(from: selectedExportData)
if let first = result.sessions.first {
    try await client.resume(sessionID: first.sessionID)
}
```

- 支持 DeepSeek `export_format_version` 为 `3` 的 ZIP、旧版 `conversations.json` 及包含该文件的旧版 ZIP。每个对话导入一个会话，使用导出指明的当前分支。旧版缺少分支标识时选最近的叶节点，v3 缺少时选最大消息编号。保留分支内的顺序、时间、标题、问题、回答和 DeepThink 内容。 [官方 DSH 导入合同](https://github.com/deepseek-ai/deepseek-harness/blob/9c2670d3bce5275e0d1610272958121af87787bb/packages/experimental/deepseek-chat-import/README.md) · [旧版导出字段](https://github.com/Tsunamistr/deepseek-viewer#关于-conversationsjson-格式)
- v3 会话中标为图片的用户附件按 `FILE.export_path` 匹配同一会话的 `chat_sessions/<id>_files/` 原件。ZIP 条目通过 CRC 校验后，支持的 PNG、JPEG 在本机解码和重新编码，移除 EXIF 等源数据，按内容摘要存入宿主的私有附件库。文件名和长度作为普通文件卡片保留在非图片、缺失原件、其他格式或图片校验失败的情况下。 [DeepSeek v3 附件规则](https://github.com/deepseek-ai/chat-demo/blob/main/src/services/chat/history/README.md#归档结构) · [DSH 导入结果](https://github.com/deepseek-ai/deepseek-harness/blob/9c2670d3bce5275e0d1610272958121af87787bb/packages/experimental/deepseek-chat-import/README.md#import-results)
- `session/history` 返回图片附件引用。宿主可用现有的 `exportSession(sessionID:)` 获得带 `images` 的会话包，通过相同的 `attachmentId` 匹配已校验图片数据。导入期间全程本地处理。续聊时 DSH 按当前模型的输入能力发送图片或文字占位。搜索、工具、网站通知等未转换片段在结果中计数，导入过程不会执行历史工具或发布账号元数据。
- 默认导入以 DeepSeek 对话 ID 去重。重复导入返回 `alreadyImported` 和零个新图片引用，已有会话及其后续对话不被改写。
- 单次接收 10 MiB 原始数据、最多 1000 个对话和 20000 个消息节点。每个 ZIP JSON 项限 4 MiB，所读 JSON 合计限 12 MiB。每次读取最多 24 个图片条目、原件合计 8 MiB，标准化后的独立图片合计最多 8 MiB，单张最多 2 MiB、长边最多 2048 像素。每条消息保留最多 4 张且合计最多 6 MiB。会话结构和必需 JSON 项在写入前校验，附件 ZIP 路径不会写入宿主工作区。

ZIP 由锁定的纯 JavaScript `yauzl@3.4.0` 读取，采用 MIT 许可证。Mac 上通过官方 DSH 执行了合成 v3 ZIP 的图片恢复、存储去重、文字模型占位、重启后向本地视觉模型夹具回放，并验证了不受支持或受损的图片保留为文件卡片。iPhone 17 Pro Max 和 iPad Pro 的通用 App 通过内嵌 DSH 导入 PNG，核对重复导入、导出附件的摘要和像素尺寸，并恢复原会话。 [依赖锁](../engine/package-lock.json)

## 选导其他分支

宿主可调用 `previewDeepSeekHistoryBranches(from:)`，展示 DeepSeek v3 ZIP 中对话的当前消息编号，以及每个其他叶节点的编号、末条内容摘要和时间（Unix 毫秒）。预览只读取会话元数据，不写入会话或图片。用户确认后，宿主使用同一份归档和预览结果提交所选的对话 ID 与叶节点 ID。默认导入仍以导出当前消息为终点，当前消息可以位于树中间。 [DeepSeek v3 消息树定义](https://github.com/deepseek-ai/chat-demo/blob/main/src/services/chat/history/toLocal.ts#L224-L260)

```swift
let preview = try await client.previewDeepSeekHistoryBranches(from: selectedExportData)
// Use the conversation and leaf IDs the user confirmed in the preview.
let selections = confirmedBranches.map {
    DSHDeepSeekHistoryBranchSelection(conversationID: $0.conversationID, endMessageID: $0.endMessageID)
}
let result = try await client.importDeepSeekHistoryBranches(
    from: selectedExportData, preview: preview, selecting: selections
)
```

引擎核对预览归档的 SHA-256，按选择顺序把每个根到叶节点的消息路径导入独立会话。它检查父子关系、消息编号递增和角色交替，并拒绝当前叶节点、树中间节点、未知身份及重复选择。每次可选择 1 至 32 条分支，展开后合计不超过 20000 个消息节点和 12 MiB。共享图片的字节在同一附件库内去重，两个会话可各自读取该图片。

其他分支的会话身份由原对话 ID 和有序的消息节点 ID 计算。重打包同一路径仍会去重。已有会话保持原记录，导出中新出现的叶节点可以另建会话。标题保留原名，末尾附上叶节点编号。导入结果的 `branch` 返回此次选择的对话 ID 和叶节点 ID。

Mac 通过已固定版本的官方 DSH 验证了预览不写入、明确选择、重打包去重、共享图片、变更归档拒绝、展开限制，以及重启后对两条分支分别续聊。Swift 客户端通过鉴权后的本机 RPC 完成预览和选导。

iPhone 17 Pro Max 和 iPad Pro 的通用验证 App 从系统 Files 打开同一结构的合成 v3 ZIP。关闭预览后会话列表仍为空。勾选一条其他分支后单独导入，再次导入返回原会话。当前分支另建会话。强制退出重开后，内嵌 DSH 用各自历史向本机模型夹具续聊。验收脚本核对了两份会话日志和工作区清理。

```sh
bash scripts/smoke-verification-progress-control-ios.sh <booted-test-simulator-UDID> <Debug-simulator-app> --deepseek-history
```

```bash
node --test engine/test/deepseek-history.test.mjs engine/test/images.test.mjs engine/test/session-trash.test.mjs
```

使用合成归档验证 v3 ZIP、旧版 JSON、分支选择、损坏归档拒绝和重启续聊。账号导入另需登录与授权。
