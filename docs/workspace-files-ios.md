# iOS 工作区文件与 Files

`DSHWorkspaceFilesView` 是面向通用宿主的 SwiftUI 文件入口，支持 iOS 15 及以上。宿主传入当前账号和项目对应的 `DSHWorkspace`。用户浏览工作区目录，通过系统 Files 选择器一次导入多个普通文件，或从文件行选择导出并在 Files 里选定目标文件夹。

```swift
NavigationStack {
    DSHWorkspaceFilesView(workspace: workspace) { event in
        // Host-specific handling for imported relative paths and operation results.
    }
}
```

iOS 15 宿主可使用 `NavigationView` 包装。自有界面的宿主也可从其文稿选择器调用 `DSHWorkspace.importFile` 和 `DSHWorkspace.exportFile`。可复用视图的回调只返回工作区相对路径与结果，导入上限默认每文件 64 MiB。

导入和导出使用系统选择器当次返回的安全作用域与 `NSFileCoordinator`，完成复制后结束访问。两种操作默认保留同名目标。导出前核对用户选定的工作区文件版本，流式复制后再检查一次，文件变化时放弃发布。单文件采用原子发布。批量导入遇到单个文件失败时保留本轮已经成功的文件，并汇报路径和失败数。入口支持文件复制，外部目录挂载及安全作用域书签未提供。[Apple 目录访问文档](https://developer.apple.com/documentation/uikit/providing-access-to-directories)

对照固定版本的 Fish Pocket 文稿选择器，覆盖系统 Files 多选导入与向选定目录复制导出。[Fish Pocket 原生 Files 实现](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/native/ios-native/caps_files.m)

## 复测

```sh
swift test --filter DSHWorkspaceImportTests
scripts/smoke-workspace-files-ios.sh <booted-ipad-simulator-udid>
```

系统测试使用 XcodeGen 2.49.1 或以上。已在 iPad Pro 11 英寸（M5）iPadOS 26.3 模拟器上通过。隔离宿主调用真实系统选择器，在「我的 iPad」测试应用的本地 Files 容器内多选和选导出目录。脚本校验取消后工作区内容、两个导入文件的原始数据、重名导出、另一个容器中指定子目录导出文件的字节，并清理本轮安装的测试 App。真机、iCloud 与第三方 Files 提供器尚未实测。

同一 `0.3.0-rc.1` 归档在相同机型的 iPadOS 26.3 与 27.2 模拟器均通过跨 App 多选和目录导出。27.2 的验收脚本使用系统搜索定位测试文件与目标目录。目录搜索会先进入结果，再由目录内的 Open 完成授权。[文件能力与验证范围](dsh-0.3-ios-capabilities.md)
