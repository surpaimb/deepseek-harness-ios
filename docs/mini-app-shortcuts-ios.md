# 从系统快捷指令打开 Mini App

在「快捷指令」的 App 快捷指令中打开 **DSH Verification**，点按要打开的 Mini App 图标。**Open Mini App** 是通用入口。已注册的英文 Siri 短语包括 “Open a Mini App in DSH Verification” 和指定名称的 “Open [Mini App] in DSH Verification”。系统动作要求设备处于已认证状态。[Apple 快捷指令](https://support.apple.com/guide/shortcuts/run-app-shortcuts-apd43295406d/ios)

系统实体查询支持按名称查找共享库和默认本机工作室内的 Mini App。快捷指令保存稳定的路由 ID，工作室条目带独立标记，因此两个安装库中的同名 ID 会打开各自的内容。每次打开时重新核查本机安装记录。删除工作室条目后，该路由不会进入共享库的同 ID 条目。宿主在启动和默认工作室安装完成后刷新系统参数。[Apple App Intents 注册示例](https://developer.apple.com/documentation/appintents/acceleratingappinteractionswithappintents)

## 复测

```sh
scripts/smoke-mini-app-shortcuts-ios.sh <booted-iphone-simulator-udid> <Debug-DSHVerification.app> --sign-simulator-clone
scripts/smoke-mini-app-shortcuts-ios.sh <booted-iphone-simulator-udid> --installed
```

`--sign-simulator-clone` 读取 XcodeGen 生成的宿主与扩展模拟器权限文件，为独立副本完成 ad hoc 包签名，并校验原产物可执行文件的 SHA-256。已有验证 App 时用覆盖安装保留数据。`--installed` 直接使用已经完成包签名的验证 App。只检查系统入口是否显示时，可以加 `--discovery-only`。测试完成后清理本轮合成包和 XCTest runner。

iPhone 17e 的 iOS 26.3 模拟器已从 Apple「快捷指令」点按唯一命名的工作室 Mini App。XCTest 确认宿主冷启动进入前台、导航标题匹配、离线 WebKit 显示同名内容。宿主内六项意图检查也通过，包括安装校验和删除后拒绝。

同一模拟器还用独立最小 App 做了签名对照。两种构建均关闭 Debug 动态库。完成 ad hoc 包签名后，系统调用真正执行了 `AppIntent.perform()`。跳过包签名、只保留链接器签名时，系统报告 `Couldn't find AppShortcutsProvider`。

```sh
scripts/smoke-shortcuts-control-ios.sh <booted-iphone-simulator-udid>
scripts/smoke-shortcuts-control-ios.sh <booted-iphone-simulator-udid> --linker-adhoc
```

第二条对照命令保留系统故障时的测试失败退出码。iOS 27.2 的宿主内路由和离线渲染已通过，包签名后的系统点按待复测。真机上的快捷指令执行、Siri 语音和锁屏认证待验收。
