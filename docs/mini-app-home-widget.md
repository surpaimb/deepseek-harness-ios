# Mini App 主屏幕小组件

完整验证 App 提供 WidgetKit 可配置小组件。打开「小应用」，在工作室的已安装列表中点击图钉。长按 iPhone 或 iPad 主屏幕，添加「Mini App 快捷入口」，再编辑小组件并选择要打开的 Mini App。点按小组件后，宿主读取当前安装版本并用既有离线 WebKit 容器打开。未选择应用时，小组件提示用户编辑选择。

取消固定后，旧入口立即失去打开权限。若小组件还显示缓存的标题，点按会提示入口不可用。宿主安装更新并同步时保留固定标识，替换显示名称，并请求 WidgetKit 刷新。刷新时刻由系统调度。 [Apple 可配置小组件](https://developer.apple.com/documentation/widgetkit/making-a-configurable-widget)

## 宿主接入

- 为自己的宿主和 Widget 扩展配置同一个 App Group、URL scheme 和 Widget kind。示例扩展的 `AppIntentConfiguration` 从 App Group 读取用户固定的条目。
- App Group 条目只包含显示名称、路由标识和固定标识。小组件链接携带固定标识，宿主在打开前重新核对固定状态，并在当前账号范围内读取安装清单。示例仅允许默认的本地工作室固定应用。多账号宿主需要在账号切换前清理旧快照，在安装更新或删除后刷新快照。
- 扩展只有一个 Foundation 数据文件和一套小组件视图。Mini App 包、WebKit 容器、工具授权和凭据由宿主处理。

## 验证

准备完整验证 App 后，构建 Debug iOS 模拟器版本，并运行 `bash scripts/smoke-mini-app-widget-ios.sh <simulator-UDID>`。脚本为宿主和 Widget 扩展添加模拟器签名。模拟器已有本次构建时，可以追加 `--installed` 跳过复制。XCTest 处理系统首次打开确认，宿主记录实际渲染结果。

在已安装包签名版验证 App 的 iOS 26 英文测试模拟器上，可以复测主屏幕放置与点按。使用一个留有空位且没有未配置 DSH 小组件的主屏幕页面。测试通过系统编辑界面添加小组件，选择本轮的合成 Mini App，再清理测试包、主屏幕小组件及独立 XCTest runner。 [Apple 主屏幕小组件操作](https://support.apple.com/en-gb/guide/iphone/iphb8f1bf206/26/ios/26)

```sh
scripts/smoke-mini-app-widget-ios.sh "$SIMULATOR_UDID" --installed --system-home-screen
```

iPhone 17e（iOS 26.3.1）已从系统小组件目录添加入口，在系统配置面板选择合成 Mini App，确认主屏幕显示该名称，再点按小组件冷启动验证 App。XCTest 核对了页面标题和离线 WebKit 内容，宿主也独立验证了渲染结果。测试在系统菜单确认移除后检查小组件已消失。

此前已实测其他账号隔离、更新后固定标识稳定、从系统 URL 冷启动和热启动渲染，以及取消固定后拒绝旧链接。内容更新后的 WidgetKit 自动刷新时序和真机运行待验收。真机需要 Apple Development 身份和覆盖宿主、扩展及 App Group 的配置描述文件。
