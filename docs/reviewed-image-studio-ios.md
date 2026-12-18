# iOS 原版 Image Studio 能力目录

App 可随 [预审插件清单](../tooling/reviewed-plugins/catalog.json) 打包 `dsh-image-gen@0.11.4`。启用后，宿主可通过 `inspectBundledImageCapabilities()` 查看原版工作台的静态模型、比例、质量、分辨率、编辑和水印选项。DSH 锁定的 Cordis `4.1.0` 挂载经构建裁剪的 `lib/index.js`，执行原版 `GET /plugins/dsh-image-gen/studio`。返回的 `schemaVersion: 1` 是面向 iOS 宿主的类型化接口。 [npm 固定发布](https://www.npmjs.com/package/dsh-image-gen/v/0.11.4)

目录里的能力来自固定插件版本。原版 `describeStudio` 在没有保存在桌面宿主的凭据时直接返回静态目录。iOS Worker 只提供恒为空的凭据查询，不接触 Keychain、宿主配置或真实服务。Worker 不注册 Agent 的工具，也没有监听 HTTP 服务。能力目录仅调用原版 Studio GET，拒绝原版桌面工作区文件探测并移除响应中的路径。应用继续使用原生 [生图](native-image-generation.md)、[编辑](native-image-editing.md) 和 [图库](image-gallery-ios.md) 接口。

构建工具验证约 30 MiB 的 npm 归档 SHA-512，再分别核对原始插件入口和裁剪后入口的固定 SHA-256。App 随包保存约 1.2 MB 的裁剪后入口、包元数据和许可证。启动工作线程前再次核对实际入口及元数据的 SHA-256。插件内部读取 `../package.json` 的地方只能得到已验证的版本字段。所需 `@deepseek-ai/schemastery@3.19.0` 来自现有 Harness 锁，网络、DNS、子进程和文件操作均按预审 Worker 的边界处理。 [预审插件构建说明](reviewed-plugins-ios.md)

宿主可在 `bundledPlugins()` 的 `inspection == "image-studio-capabilities"` 条目提供入口。用户通过现有的 `changeBundledPlugin(_:action:)` 安装和启用已随 App 发布的版本，然后调用 `inspectBundledImageCapabilities()`。在界面上将这份清单标明为插件提供的离线参数。`defaultProvider` 是原版工作台的默认显示项，实际生成仍使用宿主当前启用的图片服务。

构建机执行实际 Engine 测试时，原版入口返回 10 个提供方的静态选项，包括 OpenAI 方形 1024×1024 和 2048×2048、Gemini 不同比例选项，以及原版提供的水印状态。测试还检查运行时重开、未启用和附加 POST 参数被拒绝、路径及测试凭据未出现在投影中，以及篡改 npm 包元数据会在启动前被拒绝。使用 [预审插件构建说明](reviewed-plugins-ios.md) 中的命令复验。

## 工作区图库批量导出

宿主从同一个原生工作区取得用户选中的图库条目。插件清单中 `galleryZIPAvailable == true` 表示随包支持批量导出。安装并启用插件后，调用 `DSHWorkspaceImageGallery.exportStudioZIP(_:using:)` 可得到包含原始 PNG/JPEG 的 ZIP 数据、文件名、图片数量和原版版本。批次最多 16 张，原图合计至多 8 MiB。宿主决定通过系统分享或文件导出送往何处。

每个选中项按文件标识、长度和修改时间从工作区打开的文件描述符复核。应用验证实际图像和像素尺寸，并拒绝符号链接、跨工作区入口和重复项。Worker 仅接收经过验证的选中快照，使用内存中的请求调用原版 `POST /plugins/dsh-image-gen/zip`。Worker 的附件服务只认本次选择，数据不包含文件路径、密钥、桌面原图仓库引用或远程服务地址。原版压缩包写入器处理文件名冲突并保留原图字节，应用拒绝不完整的结果。生成、订阅登录、连接探测及原版文件写入路由仍在此接口之外。

Engine 回归实际打开原版附件 ZIP，逐个比较文件名、字节、CRC 和图片数量，覆盖 JPEG 同名冲突、插件停用、注入路径、无效参数及超限张数。Swift 测试另验证重复选择、跨工作区、文件替换与后缀不匹配，并将两张原生工作区图片经实际 Engine 的本机接口交给原版插件导出。完成同一 Engine 的构建后，使用下列命令执行 Swift 测试：

```sh
DSH_TEST_REVIEWED_ENGINE="$PWD/.artifacts/reviewed-plugins-check/Engine" \
  swift test --filter DSHWorkspaceImageGalleryTests
```

## 画布选区快照

宿主可把当前画布整理为 `DSHImageStudioCanvasSnapshot`，包含最多 48 个图形摘要、最多 16 个选中索引及一张可选的选区截图。启用插件后，`canvasSnapshotAvailable == true` 表示 App 已包含此功能。截图从宿主已选内容取得，支持最长边不超过 2048 像素、至多 2 MiB 的单帧 PNG 或 JPEG。

```swift
let snapshot = DSHImageStudioCanvasSnapshot(
    nodes: [.init(kind: .note, text: "保留蓝色背景"), .init(kind: .draw)],
    selectedIndices: [0, 1], selectionImage: screenshot
)
let review = try await client.inspectBundledImageCanvas(snapshot)
```

原版 `POST /plugins/dsh-image-gen/canvas-state` 验证形状并镜像选区，随后运行原版 `canvas_state`。有截图时再运行原版 `view_canvas`，并核对原版传给附件服务的图像 SHA-256。宿主得到 `digest`、图形及选区数量和当次截图的内容标识、格式与尺寸。每次审阅只使用本次的快照。截图不进入永久附件库。宿主可以将原始截图留在自己的画布或在用户决定后按现有流程提交为聊天附件。 [上游画布行为](https://github.com/shanliuling/dsh-image-gen/blob/0841c78d94512ff9364ccef963aa1da026d7d928/README.md#ai-canvas)

选区路由和两个原版工具在一次性的 Worker 内完成。`digest` 保留上游输出，其中也可能包含桌面工作流提示。iOS 不在此调用中启用生成、外部服务、持续画布同步或自动向模型共享。测试用实际 Engine 和 Swift 接口通过原版路由检查笔记、笔触、尺寸取整、原图摘要、空选区，以及无效形状、越界索引和错误图像。本节可用前述 Engine 与 Swift 命令复验。

共享图库已提供画布入口。用户确认审阅时，图库将当前图层渲染为 512×512 PNG，连同该图层的类型、尺寸或便笺文字交给 Worker。原版插件端回归检查了包含多张图和两张便笺的画布，结果只包含用户选中的一张便笺。 [图库画布](image-gallery-ios.md)

## 离线灵感提示词

启用 `inspirationAvailable == true` 的原版图片插件后，宿主可通过 `searchBundledImageInspiration(query:category:limit:)` 浏览、搜索和复用 **Handraw Style** 的风格、排版与主题色提示词。原版 `find_inspiration` 在本机 Worker 中运行，固定读取 `handraw-style` 数据源。空查询返回有限条目的样例，关键词可匹配中文或英文，也可以按原版分类精确筛选。返回匹配总数以及最多 20 条带标题、分类和完整提示词的结果。

```swift
let results = try await client.searchBundledImageInspiration(query: "克莱因蓝", limit: 4)
let layouts = try await client.searchBundledImageInspiration(category: "排版 · 信息图", limit: 6)
```

宿主可以把用户所选的 `hit.prompt` 带入可编辑文本框，供后续创作。在显示提示词的地方保留 `results.source` 提供的作者、项目链接及许可。数据源为 `yang0/handraw-style`，固定到原版插件所声明的 `50998b094866e22007001161bca12c892a3796b1`。App 一并保存并验证该版本的 MIT 许可文件。 [固定许可](https://github.com/yang0/handraw-style/blob/50998b094866e22007001161bca12c892a3796b1/LICENSE) · [作者说明](https://github.com/yang0/handraw-style/blob/50998b094866e22007001161bca12c892a3796b1/README.md)

这个接口的查找、浏览和提示词使用在本机完成。原版固定数据共有 435 条 Handraw 结果，当前实测主题色 C-01、信息图分类的 33 条结果、无匹配查询、禁用状态和越界输入。沿用前述 Engine 与 Swift 复验命令。 [上游灵感库说明](https://github.com/shanliuling/dsh-image-gen/blob/0841c78d94512ff9364ccef963aa1da026d7d928/README.md)

原始 npm 入口还内嵌了固定修订的 `awesome-gpt-image-2` 社区案例。541 条记录均有来源和链接，记录中没有逐条许可字段。上游在该修订的说明中明确保留第三方原作权利。App 暂存时去除这组案例及其离线注册，并在修改过的入口附有变更声明。查阅这组社区案例可打开上游画廊并查看原作者来源。 [固定案例画廊](https://github.com/freestylefly/awesome-gpt-image-2/blob/c7d293963b21c60bf338003915438cc5c39dd3ca/docs/gallery.md) · [固定修订许可说明](https://github.com/freestylefly/awesome-gpt-image-2/blob/c7d293963b21c60bf338003915438cc5c39dd3ca/README.md#disclaimer)
