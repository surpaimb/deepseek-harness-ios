# 系统照片图库与相簿

`NativeCapabilities.addPhotoToLibrary(_:)` 把宿主已确认的静态图片保存到 iPhone 或 iPad 的系统照片图库。权限与 `readSelectedPhoto(from:maxBytes:)` 的用户选择流程分开。宿主在 `Info.plist` 中设置 `NSPhotoLibraryAddUsageDescription`，并在用户主动启用时调用 `requestAuthorization(for: .photosAdd)`。之后可通过 `status(for: .photosAdd)` 显示状态。 [Apple 仅添加权限](https://developer.apple.com/documentation/bundleresources/information-property-list/nsphotolibraryaddusagedescription) · [Apple Photos 隐私接入](https://developer.apple.com/documentation/photokit/delivering-an-enhanced-privacy-experience-in-your-photos-app)

宿主从工作区读取图片，以同一份字节生成预览和保存请求。用户确认后再调用写入接口，避免确认后图片路径被替换。宿主为 DSH 注册保存工具时同样走这个确认流程。运行时将 JPEG、PNG 或 HEIC 静态图片的原始数据交给 PhotoKit。输入最多 16 MiB、单边最多 16,384 像素且总像素不超过 5,000 万。宿主按产品需要处理元数据后，再向用户展示待保存的版本。

```swift
let bytes = try await workspace.read(relativePath, maxBytes: 16 * 1024 * 1024)
guard await confirmPhotoAddition(bytes) else { return }
let localIdentifier = try await nativeCapabilities.addPhotoToLibrary(bytes)
```

授权缺失或已撤销时，写入调用返回对应的能力状态。方法等待 Photos 确认写入，成功后若 Photos 提供本机标识则返回该标识。宿主可把它作为本次保存的回执。 [Apple Photos 资源创建](https://developer.apple.com/documentation/photos/phassetcreationrequest)

## 系统相簿管理

宿主可在用户主动连接系统相簿时设置 `NSPhotoLibraryUsageDescription`，再调用 `requestAuthorization(for: .photoAlbums)`。相簿操作需要完整照片库权限。仅添加权限对应 `.photosAdd`，有限照片访问对应 `.limited`，用户选择单张图片仍可走系统照片选择器。 [Apple 照片权限和选择器](https://developer.apple.com/documentation/photokit/delivering-an-enhanced-privacy-experience-in-your-photos-app)

`photoAlbums()` 列出普通相簿，`photoAlbumAssets(in:)` 读取已选相簿中的媒体类型、日期、像素尺寸及收藏状态。两个接口均返回截断状态。`createPhotoAlbum(named:)` 创建相簿，`editPhotoAlbum(_:change:)` 支持改名、加进或移出选定的照片与视频，以及删除相簿。移出项目或删除相簿后，照片库保留原始媒体。编辑一次最多操作 20 个已选项目。 [Apple 相簿变更接口](https://developer.apple.com/documentation/photos/phassetcollectionchangerequest)

```swift
let photoTools = DSHPhotoAlbumTools { preview in
    try await confirmPhotoAlbumOperation(preview)
}
let dispatcher = DSHHostToolDispatcher(tools: photoTools.tools)
try await client.initialize(workspace: workspace, model: model, tools: dispatcher.tools)
```

`DSHPhotoAlbumTools` 通过 DSH 自身审批后，再让宿主确认读取范围或具体变更。宿主可显示模型服务、相簿名和待修改的项目。模型使用当前注册的临时标识，Photos 的原始标识留在宿主。审批后的变更会在 PhotoKit 事务中重新核对相簿身份、名称和所需权限。切换账号或工作区时，宿主创建新的注册实例。 [Apple PhotoKit 事务](https://developer.apple.com/documentation/photos/phphotolibrary/performchanges(_:completionhandler:))

通用验证 App 在会话设置提供「连接相簿」。取得完整访问权限后，宿主给当前工作区注册相簿工具。每次调用依次确认 DSH 工具和具体照片操作。读取相簿时会显示接收结果的模型服务。编辑审批卡上的缩略图由设备本地加载。点按「断开相簿」会撤下工具并结束待确认的请求。返回 App 时会复核系统权限。

## 收藏、隐藏与删除照片

宿主在 `editPhotoAssets(_:change:confirm:)` 的回调中向用户展示操作和选中的照片或视频，再征求同意。单次最多 20 项。接口支持收藏、取消收藏、隐藏、取消隐藏，以及从系统图库删除。PhotoKit 负责隐藏或删除时的系统确认，以及「最近删除」保留期。事务开始前核对完整访问权限、项目身份和审批时的状态，事务结束后重新读取实际结果。项目或授权在审批期间变化时，用户需要重新选择。 [Apple 照片变更请求](https://developer.apple.com/documentation/photokit/requesting-changes-to-the-photo-library?language=_6)

`host_photo_assets_edit` 使用最近一次相簿读取返回的 `asset_ids`。`action` 为 `favorite` 或 `hide` 时，还需提交布尔字段 `value`。`delete` 只接收 `action` 和 `asset_ids`。成功变更后，应用仍可读取的项目返回原临时标识及更新后的状态。系统隐藏相簿的认证会让已隐藏项目对应用不可见。PhotoKit 接受隐藏操作后，接口会标记这些项目不可读取并注销对应临时标识。此时用户可在系统照片 App 解锁隐藏相簿、取消隐藏。仅当 PhotoKit 仍返回原项目时，同一临时标识才可用于取消隐藏。系统图库删除和 `host_photo_album_edit` 的删除相簿有独立的入口与审批。 [Apple 隐藏项目权限](https://developer.apple.com/documentation/photos/phasset/ishidden?changes=_9%2C_9)

## 模拟器验收

在专用测试模拟器运行原生权限示例。测试应用只获得添加权限，保存一张 24×16 的合成 PNG 并检查回执。测试脚本在启动写入后检查模拟器相机胶卷中新产生的 PNG，与这次生成的文件逐字节比对。脚本随后验证撤销权限会阻止再次保存，并移除测试应用。运行后可删除专用模拟器来清理其测试图片。

```sh
bash scripts/smoke-native-permissions-ios.sh <test-simulator-UDID> --photos-fixture
bash scripts/smoke-photo-albums-ios.sh <booted-test-simulator-UDID>
```

iPad Pro 模拟器通过系统授权弹窗授予完整照片访问。Mac 回环的官方 DSH 调用设备模拟器里的 Swift 工具，实测 DSH 和宿主两级拒绝、相簿创建与改名、读取元数据、加入和移出、审批期间名称变化后拦截，以及删除相簿后照片仍在库中。最后删除测试生成的照片，撤销权限后读取被拦截。

iPhone 17 Pro Max（iOS 26.3）使用回环模型和本次生成的图片实测收藏和取消收藏、审批期间项目变化的拦截、系统弹窗确认隐藏、默认隐藏保护、系统取消并再次确认精确删除，以及撤销权限后阻止编辑。隐藏测试图保留在系统保护的隐藏相簿中。系统允许读取已隐藏项目时的取消隐藏分支及签名真机尚未验证。
