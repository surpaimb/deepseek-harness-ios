# DSH 图片与运行中追加输入

## 图片

将系统文件选择器或照片选择器交付的静态图片传给 `DSHImageAttachment(selectedImage:name:)`。Swift 通过 Image I/O 应用显示方向并转成 PNG 或 JPEG。宿主也可上传已经准备好的 PNG 或 JPEG。每条消息最多 4 张，单张最多 2 MiB，总编码图片字节最多 6 MiB。运行时接受边长不超过 2048 像素的非交错 PNG 和 JPEG。多帧图片、原始 WebP 和 GIF 会被拒绝。 [Apple Image I/O](https://developer.apple.com/documentation/imageio/cgimagesource)

```swift
let image = try DSHImageAttachment(selectedImage: selectedPhoto)
let model = DSHModelConfiguration(
    provider: "anthropic-compatible", model: userModelID,
    baseURL: userEndpoint, apiKey: userKey, inputModalities: [.text, .image]
)
try await client.initialize(workspace: workspace.rootURL, model: model)
try await client.prompt("概述这张图片", images: [image], sessionID: sessionID)
```

对自定义兼容路由，按服务所选模型的能力声明 `inputModalities`。DeepSeek 官方路由以其官方适配器公布的能力为准。ACP 客户端读取 `agentCapabilities.promptCapabilities.image` 后，可把 `image.acpContent` 加入标准 `session/prompt` 的 `prompt` 数组。工具 `read_image` 仅在当前模型接受图片时可调用，读取前需由宿主批准，路径受工作区限制。

通用图库的 `DSHImageGalleryView(workspace:studioClient:onCanvasReferences:onEdit:)` 可将用户明确选中的画布图层交给宿主。回调收到合成 PNG，或按画布顺序排列的独立图层 PNG。通用验证 App 核对打开图库时的工作区与会话，并用 `DSHImageAttachment.validatePromptBatch(_:)` 核对现有草稿与新增图片的合计限制。回调后返回消息草稿，沿用正常发送操作。 [图库画布](image-gallery-ios.md) · [上游参考](https://github.com/shanliuling/dsh-image-gen/blob/0841c78d94512ff9364ccef963aa1da026d7d928/README.md#ai-canvas)

用已启动且已安装通用验证 App 的模拟器运行 `scripts/smoke-verification-progress-control-ios.sh <UDID> <Debug-simulator-app> --canvas-references`。测试在隔离工作区生成三张原色测试图，使用正常消息入口发送两种附图，由本机回环服务核对实际 PNG 像素。 [iPhone 验收](verification.md)

图片转码后按 SHA-256 存在账号私有目录。会话日志存附件引用，打开原会话时校验字节并重放。运行时带图导出为版本 2，内含图片和日志，总上限 14 MiB，导入验证尺寸、类型与摘要。纯文本导出沿用版本 1。DeepSeek 网站导出的图片兼容性在该导入功能里单独记录。

`pngjs` 7.0.0 和 `jpeg-js` 0.4.4 为 MIT 许可，已固定到依赖锁并随 Engine 提供许可文本。

## 选取会话轮次并分享长图

在验证 App 的「本机工具」中打开「分享会话长图」。选择已结束的轮次、查看预览，再用系统分享面板发送 PNG。预览和 PNG 在本机使用同一份遮盖后的文本。会话附件、工具输入与输出、模型推理内容和运行时注入内容不进入长图。遮盖覆盖常见的鉴权头、密钥格式与内联数据 URI，分享前仍需检查预览。

Swift 宿主可以用已绑定工作区的 `DSHClient.conversationShareHistory(sessionID:)` 获取当前会话最近的可分享轮次。自有会话界面也可将其显示文本组织为 `DSHConversationShareTurn`。将用户选中的 ID 交给 `DSHConversationShareImage.prepare(turns:selectedTurnIDs:)`，先展示其返回的遮盖后内容，再用 `png()` 生成分享文件。每张图最多选择 12 个轮次，渲染另受消息数、文字长度和图片高度限制。

用 `swift test --filter DSHConversationShare` 测试历史读取、遮盖和 PNG。用 `scripts/smoke-verification-progress-control-ios.sh <UDID> <Debug-simulator-app> --conversation-share` 测试完整入口和系统分享面板。

## 运行中追加输入

现有 `prompt` 在 DSH 的下一轮队列中追加消息。`steer` 把文本提交到下一工作步骤。两者均使用官方智能体的持久化输入队列。在宿主已打开的根会话上调用 `pendingInput` 查看尚未领取的内容。宿主可对下一轮队列中的纯文本执行 `.edit`，也可 `.remove` 或在运行中移到下一步骤。原消息 ID 保持稳定。已被智能体领取的消息不能再修改。

```swift
try await client.steer("先检查刚才工具返回的状态", sessionID: sessionID)
let inbox = try await client.pendingInput(sessionID: sessionID)
if let queued = inbox.nextTurn.first(where: { $0.editable }) {
    try await client.updateQueuedInput(queued.id, action: .edit("继续完成第二项"), sessionID: sessionID)
}
```

`cancel(sessionID:keepQueuedInput:)` 可保留待处理输入。标准 ACP 会话使用 ACP 自身的取消请求。当前 Swift 插话 API 接受文本，图片仍可随常规提示排队，排队后可整条移除或移动。当前工作步骤正在退出时，官方 DSH 会将新的插话排入下一轮。队列改动有持久化日志，带图归档也保留可重放日志所需的附件。
