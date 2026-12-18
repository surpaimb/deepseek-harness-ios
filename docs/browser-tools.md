# DSH 浏览器工具

`DSHBrowserTools` 把宿主已经打开的 `NativeBrowser` 接入标准 DSH 工具审批。宿主选择可访问的来源和页面，将 `contentView` 放进自己的界面，并处理每次读取和操作的原生确认。读取确认可同时向用户说明接收页面内容的模型服务。 [WebKit 接入](native-actions.md#webkit)

```swift
let browser = try await NativeBrowser.open(allowedOrigins: reviewedOrigins)
try browser.navigate(to: selectedPage)

let browserTools = DSHBrowserTools(browser: browser, approveScroll: { url, direction in
    try await presentScrollApproval(url, direction: direction)
}, approveRegionScroll: { preview in
    try await presentRegionApproval(preview)
}) { request in
    try await presentBrowserApproval(request, modelService: displayName)
}
let dispatcher = DSHHostToolDispatcher(tools: browserTools.tools)
try await client.initialize(workspace: projectURL, model: configuration, tools: dispatcher.tools)
```

宿主处理 `approval/request`，并将后续 `tool/execute` 和 `tool.cancelled` 事件交给同一个 `dispatcher`。账号切换时使用新的浏览器和调度器。工具调用仍受浏览器的临时数据存储和来源限制。

- `host_browser_read` 在当前页面得到额外确认后返回有限的可见文字、链接和控件标签。交给模型的页面和链接地址去除查询参数及片段。控件必须可见并具有 ID。快照包含普通文本输入、`type="button"` 按钮和单选下拉列表。密码和表单提交按钮不可选。
- `host_browser_fill` 和 `host_browser_press` 使用最近的 `snapshotID` 和其中列出的 `elementID`。宿主可以显示真实页面、控件名称和即将执行的具体操作。切换页面、审批期间控件发生变化或使用旧快照时，操作被拒绝。每次操作后重新读取页面。
- `host_browser_select` 从最新快照中的单选下拉列表选择一项。模型使用 `snapshot_id`、`element_id` 和已列出的 `option_id`。宿主显示控件、选项标签和选项在网页列表中的原始顺序。WebKit 在批准后复核选项的 DOM 对象、列表位置、标签和提交值，完成后显示控件轮廓和指针。快照只包含可用选项的 ID 和标签，隐藏、禁用和多选控件排除在操作范围之外。 [Page Controller 上游选择操作](https://github.com/alibaba/page-agent/blob/9eb6b6646500264d9034dd466a4270cb9fc1ef1e/packages/page-controller/src/PageController.ts#L273) · [HTML 单选列表](https://html.spec.whatwg.org/multipage/form-elements.html#the-select-element)
- 宿主提供 `approveScroll` 时，`host_browser_scroll` 可在 DSH 和宿主均批准后向上、下、左或右滚动主文档一次。步长为该方向视口尺寸的 80％，上限 1,000 CSS 像素。再次操作前需读取新快照。
- 宿主提供 `approveRegionScroll` 时，快照的 `controller.regions` 包含有 ID 的可见滚动区域、标签和方向。扫描最多检查主文档的前 512 个元素，最多列出 12 个区域。`host_browser_scroll_region` 用快照和区域 ID 请求单步操作。宿主确认来源、区域标签和方向后，WebKit 复核同一 DOM 对象及其可见性和滚动轴。只有选中的区域会移动，返回实际位移，完成时原生提示标记该区域。
- 网页内容按非可信数据交给模型。站点本身可能为按钮或文本输入绑定脚本，宿主根据展示的页面和操作决定是否授权。

将 `NativeBrowser.contentView` 嵌入宿主后，网页上方的原生提示会显示等待确认、读取或操作、完成、拒绝与取消。成功点击、填写或选择后，轮廓与指针短暂标记 WebKit 验证过的可见控件。导航清理提示，滚动和缩放清理控件标记。触控由 WebKit 接收，VoiceOver 可读到状态与控件名。启用系统「减少动态效果」时使用静态反馈。宿主可读 `activity` 或将 `showsActivityFeedback` 设为 `false`。 [Apple 减少动态效果](https://developer.apple.com/documentation/uikit/uiaccessibility/isreducemotionenabled)

活动层内置 `@page-agent/ui` 1.12.4 的只读状态面板和 `ai-motion` 0.4.8 的 WebGL 边框。两者运行在单独的临时 WebKit 视图，只接收固定的执行阶段与外观标记。网页、模型文本、输入值和控件 ID 都由原来的 Swift 层管理。系统减少动态效果或渲染边框不可用时，原生反馈仍可使用。归档校验值和 MIT 许可随该视图资源打包。 [固定 npm 归档暂存](../scripts/stage-browser-effects.py) · [组件声明](../Sources/DSHRuntime/Resources/BrowserEffects/Sources.txt)

通用验证宿主在 iPhone 和 iPad 模拟器上使用本机网页和模型夹具验收。验证覆盖 DSH 拒绝、额外原生拒绝、可见控件枚举、过滤提纲中的输入值和隐藏内容、去除地址的查询参数和片段、审批后的中文填入和按钮点击、拒绝滚动时位置保持、批准后移动和旧快照拒绝。两种设备均收到原生状态、控件标记和上游动效。

`@page-agent/page-controller` 1.12.4 的 DOM 读取及文档双轴滚动在 WebKit 隔离脚本环境中运行。模型收到带横纵视口尺寸和可滚动范围的语义提纲。每次读取最多遍历主文档 720 个节点、32 层，提纲中的控件限于 Swift 层已列出的控件。提纲排除 iframe、Shadow DOM、表单输入值和可编辑区域，并省略上游状态文本中的地址。宿主负责确认和控件定位。锁定归档和 MIT 许可随资源记录，可通过暂存脚本复现。 [适配脚本](../scripts/stage-browser-page-controller.py) · [来源与校验值](../Sources/DSHRuntime/Resources/PageController/Source.txt) · [上游控制器](https://github.com/alibaba/page-agent/blob/9eb6b6646500264d9034dd466a4270cb9fc1ef1e/packages/page-controller/src/PageController.ts) · [WebKit 隔离环境](https://developer.apple.com/documentation/webkit/wkcontentworld)

更新 Swift Package 资源后，若旧构建的 App 包内缺少 `dsh-ios-runtime_DSHRuntime.bundle/PageController`，先清理旧 Xcode 构建再重新编译。模拟器脚本会检查此目录，使用当前 App 包执行验证。

`scripts/smoke-browser-select-ios.sh <booted-simulator-UDID>` 使用独立的 iOS WebKit 宿主、Mac 上的官方 DSH 以及回环模型与网页夹具。iPhone 17e 通过双重拒绝、选项过滤、私密值隔离、批准期间检测 DOM 变化，以及准确选择重名选项。成功选中后验证网页事件、原生指针和活动面板。该脚本也回归读取、填写、点击、滚动和下载。

iPhone 17 Pro Max 和 iPad Pro 均通过扩展后的同一脚本。已实测文档左右滚动、区域横纵滚动，以及拒绝时两层滚动位置保持。隐藏或被祖先裁切的区域排除在快照外，审批期间换成同 ID 的区域会被拒绝。完成后可见区域轮廓、指针、page-agent 面板与 ai-motion 光效。

## 网页文件传输

宿主可给 `DSHBrowserTools` 提供 `Downloads(workspace:authentication:approve:)`。网页快照列出主文档中可见的同源 `download` 链接。`host_browser_download` 使用其中的 `link_id` 和最近的 `snapshot_id`。DSH 和宿主均确认后，运行时复核链接再发出请求。单个文件最多 16 MiB，使用原子写入保存到 `browser-downloads` 中的新文件。签名链接的查询参数留在宿主，下载拒绝重定向。本机测试允许回环 HTTP。 [URLSession 流式读取](https://developer.apple.com/documentation/foundation/urlsession/bytes%28from%3Adelegate%3A%29)

默认使用无 Cookie 的独立会话。宿主可显式选择 `.browserSession`，在确认页告知用户将使用当前网页登录状态。读取在隔离的 WebKit 脚本环境中执行，Cookie 由当前网页的非持久数据存储处理。模型只能收到工作区文件路径和字节数。分块响应也按实际读取的字节数限额。网页的连接策略依然适用。需要普通登录表单时，宿主给 `NativeBrowser.open` 提供 `approveForm`，仅确认同源主文档提交。 [实现](../Sources/DSHRuntime/NativeBrowser.swift) · [WebKit 非持久数据存储](https://developer.apple.com/documentation/webkit/wkwebsitedatastore/nonpersistent())

iOS 18.4 起，宿主可为单个已授权来源配置 `NativeBrowser.UploadAccess`。用户在真实网页点选文件输入框后，宿主展示来源并选择一个文件。运行时把选定普通文件读入私有暂存区，再把副本交给 WebKit。普通同源表单可使用本次选择提交一次 POST。旧系统没有此受控上传接口。宿主 API 不接受模型提供的文件路径。 [WebKit 上传面板](https://developer.apple.com/documentation/webkit/wkuidelegate/webview%28_%3Arunopenpanelwith%3Ainitiatedbyframe%3Acompletionhandler%3A%29)

`bash scripts/smoke-browser-upload-ios.sh <simulator-UDID>` 使用实际 WebKit 界面验证文件面板取消、确认和 multipart 表单上传，同时验证登录表单拒绝后重试、HttpOnly 登录 Cookie 的同源下载、分块响应和重定向拒绝。合成服务核对原始字节和实际请求次数。完整版的 `smoke-example-ios.sh` 另外验证独立会话的下载双重审批、过期快照和超限拒绝。

iPhone iOS 26.3 和 iPadOS 27.2 另用同一 0.3.x 归档和独立 Swift 宿主实测了真正的跨 App 系统文件选择器、同源上传及授权范围。
