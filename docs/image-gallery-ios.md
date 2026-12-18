# iOS 工作区图库

`DSHImageGalleryView` 显示当前工作区的 `generated-images/`。图库识别生成器和编辑器写入的 UUID 命名 PNG、JPEG 文件，按文件修改时间排列。宿主可以在自己的界面打开图库，并接收用户主动选择编辑的图片。

```swift
import DSHRuntime

DSHImageGalleryView(workspace: workspace) { image in
    openImageEditor(for: image.relativePath)
}
```

图库直接读取工作区目录。关闭并重开后可重新发现生成、编辑和导入的图片。缩略图最长边为 320 像素，预览最长边为 1600 像素。预览和分享先验证内容格式、静态帧、8 MiB 文件限制与像素尺寸。文件读取沿用工作区相对路径与禁止符号链接的边界。 [Apple Image I/O 缩略图](https://developer.apple.com/documentation/imageio/cgimagesourcecreatethumbnailatindex(_:_:_:))

- 点按加号可打开 Files 选择一张 PNG 或 JPEG。运行时协调读取，按生成器同样的规则验证并规范化方向和元数据，再以新的 UUID 写入图库。
- 点按预览里的星标可收藏或取消收藏。图库工具栏的筛选菜单支持全部图片、收藏、PNG 和 JPEG。收藏保存在当前工作区的 `.generated-images-favorites/`，重开 App 后可以重新读取。收藏对应文件快照，同一路径写入替代文件后需要重新收藏。 [上游图库与收藏](https://github.com/shanliuling/dsh-image-gen/blob/0841c78d94512ff9364ccef963aa1da026d7d928/README.md#-图库收藏与批量管理)
- 预览中的旋转图标打开本机编辑。可向左或向右旋转 90°、水平或垂直翻转，以及拖动裁剪框的四条边。再次点按裁剪图标可预览裁剪结果。VoiceOver 可选择任一边并增减位置。确认后会用原始像素另存为一张新图，整个流程在当前设备执行。PNG 保留透明度，JPEG 重新压缩。旋转和翻转采用 8 位像素，每张输出仍限 8 MiB。
- 打开预览后点按分享，在系统面板选取「存储到文件」或其他接收方。系统面板获取一份临时副本，临时副本与面板生命周期绑定。 [Apple 分享面板](https://developer.apple.com/documentation/uikit/uiactivityviewcontroller)
- 点按删除并确认后，图片会移到当前工作区的 `.generated-images-trash/`。原文件相对路径在确认期间被替换时会要求刷新图库。宿主调用归档接口可获取保存位置。
- 点按选择图标，选取一至八张图片后点按叠层图标打开本机画布。可拖动和缩放图层、置顶或移除、添加便笺和笔触，并逐步撤销或重做。VoiceOver 可选择图层并沿四个方向移动，画布会读出图层当前位置。保存后图库增加一张 1024×1024 透明背景 PNG。原图保持原样，保存的 PNG 会合并当前图层。
- 点按收纳盘图标可命名并保存可编辑画布。图库底部的文件夹可重开保存的画布，继续调整图层、便笺和笔触，并保存到同一项目。长按保存图标可另存一份可编辑版本，点按勾选图标仍可导出合成 PNG。项目留在原工作区，即使原图后来移出图库，保存时确认的图像快照也可以恢复。归档项目须再次确认。
- 宿主提供 `studioClient` 且用户启用随包的 `dsh-image-gen` 后，可在画布上让原版 Studio 本机审阅单个已选图层，也可从图库多选并导出 ZIP。每批最多 16 张、合计 8 MiB。画布和 ZIP 都接收当前工作区内已经复核的选中快照。原版工作台打包已选文件，系统面板决定保存位置。 [原版 Studio 接入](reviewed-image-studio-ios.md)
- 宿主提供 `onCanvasReferences` 后，画布回形针可进入选层模式。点选的图层会单独预览，可保持位置和叠放顺序合成一张 PNG，也可将两至四个所选图层裁成独立 PNG。通用 App 将图片放入打开图库时的会话草稿，用户点发送后才会提交给配置的模型。取消后继续编辑原画布。 [对话附图](conversation-input.md)

自定义图库可以通过 `DSHWorkspaceImageGallery.favoriteImageIDs(in:)` 获取当前列表中收藏的图片 ID，并在用户操作后调用 `setFavorite(_:for:)`。两种接口均使用图库提供的工作区图片快照。

自定义编辑器可通过 `DSHWorkspaceImageTransform.applying(_:)` 按操作顺序组合几何变换，用 `cropped(to:)` 设置裁剪区域，然后调用 `DSHWorkspaceImageGallery.saveEditedCopy(of:transform:)`。裁剪边界以旋转和翻转后图像的左上角为原点，采用 0 至 1 的比例，内部以万分位保存，导出时向外对齐原始像素。调整裁剪后的图像方向时，选区随图像移动。保存时重新读取被选中的文件快照并按 EXIF 方向校正，返回新图片相对路径。源图片和其他同名内容保持原样。

可编辑项目在 `.image-canvases/` 原子写入单个带版本的文件。项目内图像最多八张、合计 8 MiB，图层上限为 16，保留已选图像字节、各图层顺序和几何布局。打开时验证格式、图像边界和图层数据。保存前核对打开时的文件快照，两个窗口先后更新同一项目时，早先打开的编辑器会提示重新读取。归档移动至该工作区的 `.image-canvases-trash/`。

## 构建与验证

macOS 的 Swift 测试使用本地合成图片，覆盖文件边界、导入规范化、预览、可分享原始字节、可恢复归档和收藏隔离。独立 iOS 验证 App 使用 XcodeGen 2.49.1 或更新版本和 Xcode。

```bash
swift test --filter DSHWorkspaceImageGalleryTests
swift test --filter DSHWorkspaceImageTransformTests
swift test --filter DSHWorkspaceImageCanvasTests
out="$PWD/.artifacts/image-gallery-smoke"
mkdir -p "$out"
cp -R Examples/ImageGallerySmoke/{ImageGallerySmokeApp.swift,Tests,project.yml} "$out/"
xcodegen generate --spec "$out/project.yml" --project "$out"
xcodebuild -project "$out/DSHImageGallerySmoke.xcodeproj" -scheme DSHImageGallerySmoke \
  -destination 'platform=iOS Simulator,id=<simulator-UDID>' -derivedDataPath "$out/sim-build" \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
xcodebuild -project "$out/DSHImageGallerySmoke.xcodeproj" -scheme DSHImageGallerySmoke \
  -destination 'generic/platform=iOS' -derivedDataPath "$out/device-build" CODE_SIGNING_ALLOWED=NO build
```

- 四项 macOS 测试通过。重复导入不会覆盖文件，带错误扩展名的内容、越界尺寸、跨工作区读取、符号链接替换和陈旧确认均被拒绝。
- iPhone Air 的 iOS 26.3.1 模拟器打开了真实缩略图及预览、收到编辑路径回调并打开系统分享面板。取消移除会保留原图，确认移除后再次启动也只显示当前图库内容。验证使用合成图片。实际 Files 提供方选择和向第三方分享仍待实测。
- iPhone Air 的 iOS 26.3 模拟器实测 PNG 和 JPEG 筛选、收藏、重开 App 后仅显示已收藏项，以及取消收藏后的空状态。macOS 七项回归全部通过，包含同路径替换、跨工作区隔离，以及原版 Studio ZIP 和画布合约。
- 本机编辑通过十项 Swift 回归，新增检查覆盖旋转与翻转的像素位置、透明度、编辑顺序、JPEG 方向与原始分辨率、原图保留和过期快照拒绝。独立图库 App 的 iOS 模拟器目标已构建。
- iPhone 17 Pro Max 模拟器实测通过无障碍名称打开编辑器，顺时针旋转并水平翻转后保存副本。原图和副本都可从图库打开。导出的实际 PNG 为 1440×1920，逐个比对 2,764,800 个像素，RGBA 与预期变换完全一致。
- iPhone 17 Pro Max 模拟器实测顺时针旋转后拖动左裁剪边，预览并另存为 1080×1920 的 PNG。原图仍保留，副本的 2,073,600 个像素与预期选区完全一致。十二项 Swift 回归通过，覆盖透明像素、选区随方向变化、JPEG 原始分辨率裁剪和工作区文件隔离。
- iPhone 17e 模拟器实测从图库选取 PNG 和 JPEG、拖动图层并核对位置、添加便笺和笔触、撤销重做、保存并重新打开副本。两张原图仍在，实际保存的 PNG 为 1024×1024，含 Alpha 通道。15 项 Swift 回归通过，其中包括像素顺序、过期快照及向原版 Studio 只提交所选图层。
- iPhone 17e 模拟器七项图库回归通过。新增用例在冷启动后打开已命名的画布，修改原便笺，保存到同一项目并再次打开确认。17 项 Swift 回归通过，另核对原图归档后重开、保存前后的像素、跨工作区拒绝、旧编辑器覆写防护，以及不兼容格式拦截。
- arm64 iPhoneOS 无签名构建通过。
