# 工作区生图

宿主可把 `DSHImageGenerator` 注册为 `host_generate_workspace_image`，通过自己选择的 OpenAI 兼容 HTTPS 生图服务，把一张图片保存到当前工作区的 `generated-images/`。这是共享运行时的 Swift 工具接入。Fish Pocket 的参考组件 `dsh-image-gen` 还提供图片编辑、画布和图库等功能。 [OpenAI 图片生成协议](https://developers.openai.com/api/reference/resources/images/methods/generate) · [Fish Pocket 的组件记录](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/THIRD_PARTY_NOTICES.md#L21-L26)

## 宿主接入

通用验证 App 可在创建或恢复会话前展开「工作区图片服务」，启用后填写服务基地址、模型和 API Key。启用状态和非密钥配置保存在 App 内，Key 写入验证宿主的 Keychain。模型提出生图请求时，先在「工具审批」允许一次，再确认服务、模型、尺寸和完整提示词。验证 App 默认生成一张正方形图片到工作区。

为当前账号创建工具与 `DSHHostToolDispatcher`，使用传给 DSH 的同一个 `DSHWorkspace`。模型只提交提示词。提供商地址、模型、尺寸和返回格式由宿主固定在配置中。工具先经过 DSH 常规审批，再调用宿主的原生确认界面。确认内容包括完整提示词、提供商地址、模型、尺寸和单张输出。宿主可从当前账号的 Keychain 条目读取凭据，也可在内存传入临时凭据。切换账号时，宿主结束原事件监听并释放原调度器和工具。

```swift
let configuration = try DSHImageGenerationConfiguration(
    baseURL: selectedImageProviderBaseURL,
    model: selectedImageModel,
    size: .square
)
let generator = DSHImageGenerator(
    configuration: configuration,
    workspace: workspace,
    credentials: .keychain(DSHCredentials(hostBundleID: bundleID), account: scopedImageAccount)
)
let tool = generator.hostTool { request in
    try await presentImageGenerationConfirmation(request)
}
let dispatcher = DSHHostToolDispatcher(tools: [tool])
try await client.initialize(workspace: workspace.rootURL, model: chatModel, tools: [tool])
// 订阅 client.events() 后，将工具事件交给 dispatcher，并处理常规审批。
```

配置指向服务的 API 基地址，例如 `https://example.com/v1`，运行时追加 `/images/generations`。服务应返回单张 `data[0].b64_json`。默认使用服务原生的内联返回模式；需要显式发送 `response_format: "b64_json"` 的兼容服务可选择 `.requestBase64`。HTTP 重定向、URL 形式的结果和超限响应均会被拦截。凭据与图片二进制留在 Swift，DSH 工具回执包含工作区相对路径和尺寸。

图片生成使用 120 秒的请求资源时限。JSON 响应最多 12 MiB，图片最多 8 MiB，尺寸单边最多 4,096 像素且总像素不超过 1,200 万。运行时验证单帧 PNG 或 JPEG、检查所选尺寸并重新编码，随后一次性写入新文件。 [Apple URLSession](https://developer.apple.com/documentation/foundation/urlsession) · [Apple Image I/O](https://developer.apple.com/documentation/imageio)

## 复现

使用 Node.js 24.23.0、Swift 和 OpenSSL 运行。测试启动真实 DSH 引擎及本机 HTTPS 生图服务，使用合成聊天模型、测试证书和临时凭据。

```sh
node scripts/smoke-image-generation.mjs
```

传入 Debug 版 `DSHVerification.app` 可验证同一夹具和 App 内嵌 Node。脚本创建独立的 iPhone 17 Pro Max（iOS 26.3），仅在该模拟器安装临时测试 CA，并在结束后关闭和删除它。

```sh
node scripts/smoke-image-generation.mjs --ios-app /absolute/path/to/DSHVerification.app
```
