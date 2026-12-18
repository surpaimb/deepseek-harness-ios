# 会话进度小组件和实时活动

Swift 宿主将当前会话进度投影成 `DSHSessionProgress`。快照只包含随机路由 UUID、运行状态和更新时间，供产品自己的扩展读取。可展示运行中、待审批、完成和中断。工具名称、审批细节和对话内容留在宿主会话页。实时活动的处理中状态在长时间未收到更新时会提示打开宿主查看。

## 宿主接入

1. 为 App 和 WidgetKit 扩展开启同一个产品专用 App Group。在宿主 Info.plist 设置 `NSSupportsLiveActivities`，为产品自己的会话路由注册 URL Scheme 或 Universal Link。
2. 保存在当前账号下可查询的随机路由 UUID。会话状态变化后调用 `DSHSessionProgressStore(appGroup:).publish(_:)`，并在展示内容变化时调用 `WidgetCenter.shared.reloadTimelines(ofKind:)`。扩展的 TimelineProvider 读取同一 App Group 的快照。系统决定何时刷新。 [WidgetKit 刷新规则](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date/)
3. 启动前台会话时，按用户选择检查 `DSHSessionLiveActivities.areEnabled` 并调用 `start(_:)`。随后调用 `publish(_:)` 更新状态。终态结束实时活动，保留短暂的完成提示。活动使用 ActivityKit 的本地更新。 [ActivityKit 生命周期](https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities)
4. 扩展使用 `DSHSessionProgressLink.make(scheme:routeID:)` 构造系统点按目标。宿主接收后调用 `routeID(in:scheme:)` 解析，再检查当前账号和会话权限，打开原会话页。审批在会话页完成。退出登录或切换账号时，清理共享快照、刷新 WidgetKit 时间线，并调用 `DSHSessionLiveActivities.dismissAll()`。
5. iOS 18 起可添加 `SessionProgressControl`。将 `OpenProgressSessionIntent` 一起编入宿主和 WidgetKit 扩展，在 Widget Bundle 中按系统版本注册控制项。系统要求设备解锁后在前台执行 `OpenIntent`。意图从本地 App Group 读取当前会话的随机路由，宿主再次核对路由及当前账号，再打开会话。共享快照为空时直接打开宿主的通常入口。 [Apple 控制开发文档](https://developer.apple.com/documentation/WidgetKit/Creating-controls-to-perform-actions-across-the-system) · [本机解锁策略](https://developer.apple.com/documentation/appintents/intentauthenticationpolicy/requireslocaldeviceauthentication)

快照类型支持 iOS 15。ActivityKit 封装使用 iOS 16.2 起的内容更新接口。示例 App 和扩展使用 iOS 17 的 SwiftUI 小组件 API。示例展示主屏幕小组件、实时活动锁屏视图和灵动岛的紧凑、最小及展开视图。不同设备按系统支持呈现。APNs 推送、独立 Watch 扩展和系统后台保活仍需按产品需求接入。 [Apple Live Activity 展现形式](https://developer.apple.com/documentation/activitykit/displaying-live-data-with-live-activities)

## 通用验证 App

完整构建的 WidgetKit 扩展提供「会话进度」主屏幕和锁屏小组件，以及 iOS 18 起的控制中心入口「打开当前会话」。控件和小组件共用当前本机会话的快照。运行、工具审批、提问与回合结束时，宿主将实际 DSH 事件投影成运行中、待确认、完成和中断状态。

App Group 文件只含随机 UUID、状态与时间。真实会话 ID、当前账号和工作区路径的映射保存在宿主私有目录。系统点按前台打开宿主，宿主重新核对映射和当前会话，再通过本机 DSH 恢复既有会话并定位到会话区。切换会话会撤销旧入口。锁屏进度卡片的实际放置、主屏幕卡片后续自动刷新时序和真机锁屏认证待验收。

在已安装完整验证 App 的 iOS 26 英文测试模拟器上可运行下列命令。传入 Debug 模拟器产物路径时，脚本签名并安装独立副本。测试使用单独的账号、工作区、模型服务和会话，结束后移除控件并清理测试数据。

```sh
bash scripts/smoke-verification-progress-control-ios.sh "$SIMULATOR_UDID" --installed
bash scripts/smoke-verification-progress-control-ios.sh "$SIMULATOR_UDID" --installed --home-widget
bash scripts/smoke-verification-progress-control-ios.sh "$SIMULATOR_UDID" "$DEBUG_SIMULATOR_APP"
```

iPhone 17e（iOS 26.3.1）已通过实际系统操作添加、点按和移除控件。XCTest 确认宿主进程冷启动后打开同一 DSH 会话，界面显示测试消息和持久化回复。生命周期报告核对四种状态、独立随机路由和当前账号工作区绑定。

同一模拟器也通过系统小组件目录添加了「会话进度」，主屏幕小组件显示真实本机测试会话的「已完成」状态。点按时宿主进程处于退出状态，随后恢复同一会话 UUID，并显示保存的测试消息和回复。测试最后从主屏幕移除小组件。生命周期报告核对运行中、完成、独立随机路由及账号工作区绑定。`--home-widget` 使用已有签名模拟器构建时无需重新安装 App。

## 独立样例验收

在装有完整 Xcode、模拟器和 XcodeGen 2.49.1 的 Apple Silicon Mac 上执行。

```sh
bash scripts/smoke-session-progress-ios.sh "$SIMULATOR_UDID"
bash scripts/smoke-session-progress-ios.sh "$SIMULATOR_UDID" --control-center
```

第一条命令验证独立宿主和扩展的编译签名、App Group 四态读写与清除、系统 URL 分发和冷启动恢复。设备允许 Live Activities 时，额外验证实际 ActivityKit 启动、审批状态更新和结束。iOS 18 及更新系统中，宿主直接执行与控制项相同的 App Intent，核对空快照和会话路由。省略 UUID 时仅构建两者。

`--control-center` 使用独立的测试会话，在已启动的英文 iPhone 测试模拟器上操作真实控制中心。脚本先核验模拟器宿主与扩展的签名和 App Intents 元数据。XCTest 通过系统目录添加「Open current session」，退出编辑，点按控件并核对宿主冷启动后的会话。测试再通过该控件自身的移除按钮清理。已有独立样例或测试 runner 时，脚本会退出以保留已有数据。主屏幕进度卡片、锁屏和灵动岛外观仍需分别在系统界面验收。 [Apple 控制中心操作](https://support.apple.com/en-sg/guide/iphone/-iph59095ec58/ios)

2026 年 12 月 13 日在 iPhone 17 Pro Max（iOS 26.3.1）模拟器实测通过。验证报告记录了四态 App Group 读写和清除、拒绝额外链接参数、前台与冷启动的会话链接，以及 ActivityKit 启动、待审批更新和结束。

宿主内直接执行控制项的 App Intent 时，共享区为空会保留会话首页，写入快照后会打开会话。模拟器宿主与扩展均生成了 App Intents 元数据，无签名 arm64 设备构建通过。

同日在 iPhone 17e（iOS 26.3.1）模拟器从系统目录添加了独立样例的控制项。点按后，已退出的进程冷启动到会话页并显示「Session opened」和「Completed」。测试随后从控制中心移除该控制项并确认它已消失，共 1 项通过。系统点按证据覆盖独立会话进度样例。真机锁屏认证待验收。
