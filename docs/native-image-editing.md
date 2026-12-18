# 工作区图片编辑

`DSHImageEditor` 把宿主选中的工作区图片和用户确认的编辑指令发送到所选服务的 `/images/edits`。输出为工作区 `generated-images/` 中的新文件。该接口使用单张 `image[]` 文件的 HTTPS multipart 请求，可附带一张 `mask`，并读取 `data[0].b64_json`。 [OpenAI 图片编辑协议](https://developers.openai.com/api/reference/resources/images/methods/edit)

## 宿主接入

把 `host_edit_workspace_image` 注册到当前账号的 DSH 工具调度器。模型提供编辑指令。常规 DSH 审批通过后，宿主让用户从当前工作区选择原图及可选蒙版。再次确认时，展示 `DSHImageEditPreview` 的原图、蒙版快照、完整提示词、服务端点、模型和尺寸。确认后发送的就是这些快照。原路径后来写入的内容不会替换已确认的字节。

```swift
let editor = DSHImageEditor(configuration: imageConfiguration, workspace: workspace,
                            credentials: imageProviderCredentials)
let tool = editor.hostTool(select: presentWorkspaceImageSelection,
                           confirm: confirmImageEditPreview)
// 将 tool 与当前账号的其他工具一同注册，再按宿主规则响应 DSH 审批。
```

图库等宿主界面已取得用户选择时，可直接使用 `edit(_:selection:confirm:)`，仍须通过上传确认。用户拒绝时返回 `nil`，成功时返回新图片的相对路径、尺寸及 MIME 类型。

验证 App 先启用「工作区图片服务」，从右上图库导入或选择图片。点编辑后可直接填写指令，也可让 DSH 使用所选图片。用画笔标记局部时，可以调整笔刷粗细、擦除、撤销、重做和重置。确认画布后保留一份内存蒙版，发送前仍会展示原图、蒙版、提示词和服务端点。VoiceOver 可在画布上移动光标，并绘制或擦除当前的位置。

每次连续的绘制或擦除手势记为一步，VoiceOver 的单次绘制或擦除同样可撤销。撤销后新增笔画会清除原有重做记录。重置会清空画布和历史，历史只保存在当前图片的蒙版草稿中。点按「应用蒙版」使用当时画布上的笔画生成 PNG。 [原版 Studio 画布](https://github.com/shanliuling/dsh-image-gen/blob/0841c78d94512ff9364ccef963aa1da026d7d928/src/client/tl/studio-tl-canvas.tsx)

其他 iOS 宿主可展示 `DSHImageMaskCanvas(workspace:sourcePath:onConfirm:)`，把返回的选择交给 `DSHImageEditor`。涂抹区域会在同尺寸 PNG 蒙版中变为完全透明；擦除恢复为不透明。蒙版绑定绘制时原图的字节和工作区。原图在绘制后被替换时，需要重新标记。SDK 同时支持宿主通过 `maskPath` 选择工作区内已有的蒙版。

原图支持读取工作区内最多 8 MiB 的单帧 PNG 或 JPEG。蒙版须为小于 4 MB 的单帧 PNG，具备完全透明的像素，并与定向校正后的原图同尺寸。完全透明区域指示需要编辑的位置。运行时在确认为止保留重新编码的快照，使用工作区的安全读写路径和同一套响应上限、媒体校验及跳转拦截。 [蒙版说明](https://developers.openai.com/api/docs/guides/image-generation#edit-an-image-using-a-mask) · [生图共享限制](native-image-generation.md)

## 复现

在 Node.js 24.23.0、Swift 和 OpenSSL 环境运行。本机 HTTPS 夹具验证普通及原生拒绝、取消选择、PNG 原图与透明蒙版、JPEG 原图、选中路径被替换时仍发送确认快照，以及对越界路径、无效蒙版、URL 型结果与重定向的拦截。桌面夹具还检查绘制后被替换的原图在上传前被拒绝，并核对实际 multipart 蒙版的尺寸、笔画透明度、橡皮擦及画布坐标。

```sh
node scripts/smoke-image-generation.mjs --edit
```

传入 Debug 版 `DSHVerification.app` 可以用相同夹具验证 iOS App 内嵌 Node。脚本创建独立的 iPhone 17 Pro Max（iOS 26.3），仅在该设备安装临时测试 CA，并在运行后关闭和删除设备。

```sh
node scripts/smoke-image-generation.mjs --edit --ios-app /absolute/path/to/DSHVerification.app
```

`Examples/ImageGallerySmoke` 的 `testPaintEraseResetAndApplyMask` 在 iPhone 17 Pro Max 模拟器实测绘制、擦除、撤销、重做、重置和应用蒙版。`swift test --filter DSHImageMaskHistoryTests` 会重放同样的笔画，逐像素核对蒙版透明度，并检查笔画上限、源图字节和工作区绑定。 [上游组件记录](reference-image-session-plugins.md)
