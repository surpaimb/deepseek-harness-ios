# Apple Watch 进度与审批

`DSHWatchSupport` 是独立 Swift 产品。iPhone 和 Watch 宿主各保留一个中继对象，分别使用 `DSHWatchPhoneRelay` 和 `DSHWatchClient`。两个对象分别管理各自进程里的 `WCSession`。同时使用 WatchConnectivity 的宿主应统一委托入口。 [Apple WCSession](https://developer.apple.com/documentation/watchconnectivity/wcsession)

## iPhone 宿主

调用 `activate()` 后通过 `availability` 检查激活、配对、配套 App 安装和实时可达状态。`publish` 发送会话 UUID、阶段和可选百分比。`offerApproval` 发送审批 UUID、会话 UUID 和截止时间，有效期最多 120 秒。宿主先在 iPhone 显示操作详情并保留审批与操作的映射，再发起 Watch 审批。消息只包含这些标识和状态。

iPhone 中继根据设备配对和安装状态、审批 UUID、会话 UUID、墙钟截止时间和单调时间校验决定。校验通过后先消费一次性审批，再调用 `onDecision`。宿主使用当前操作和业务授权完成审批。切换账号或停止会话时调用 `clear()`，撤销单次审批用 `revokeApproval`。

## Watch 宿主

保留 `DSHWatchClient`，观察 `status`、`progress` 和 `approvals`，按最新应用上下文刷新界面。客户端隐藏过期的审批和已有实时请求的审批。iPhone 实时不可达时显示连接状态，等待用户再次确认后提交。 [Apple WatchConnectivity 传输](https://developer.apple.com/documentation/WatchConnectivity/transferring-data-with-watch-connectivity)

```swift
import DSHWatchSupport

@MainActor
func enableWatchRelay(_ watch: DSHWatchClient) throws {
    try watch.activate()
}

@MainActor
func approveOnWatch(_ approval: DSHWatchApproval, with watch: DSHWatchClient) async throws -> DSHWatchDecisionReceipt {
    try await watch.respond(to: approval.id, choice: .allowOnce)
}
```

`respond` 使用实时消息，回执同时匹配审批与会话 UUID。`.accepted` 表示决定已送达 iPhone 宿主的回调，操作结果由宿主发布下一次进度。`.noLongerPending` 表示审批已处理、撤销、过期或会话已变化。遇到不可达、无回执或未激活状态时，请用 iPhone 确认操作状态。客户端不会排队或自动重发。自定义 Watch 宿主已有的无回执消息和 `DSHWatchDecision.userInfoKey` 后台队列仍由 iPhone 的同一校验路径处理。

## 通用验证 App

使用 `project.full-watch.yml` 生成带配套 Watch App 的通用验证工程。此配置在常规完整功能上嵌入 `dev.dshruntime.verification.watchkitapp`。使用已签名设备时，Watch target 需要与 iPhone App 对应的签名和预配。

```sh
bash scripts/prepare-example-ios.sh
example="$PWD/Examples/VerificationApp"
xcodegen generate --spec "$example/project.full-watch.yml" --project "$example"
project="$example/DSHVerificationWatchProfile.xcodeproj"
resolution="$project/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$resolution"
cp Optional/NativeMath/Package.resolved "$resolution/Package.resolved"
open "$project"
```

在 Apple 芯片 Mac 上可单独编译模拟器产物，保留常规 iPhone App 的构建缓存。

```sh
xcodebuild -project "$project" -scheme DSHVerification -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .artifacts/verification-watch-profile -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO build
```

在 iPhone 的本机工具菜单打开 **Apple Watch**，启用会话进度。本次 App 运行期间，Watch 接收当前会话的匿名标识和阶段。进度同步每次启动时默认关闭。遇到普通工具审批时，在 iPhone 核对请求，再在审批栏点 **转交 Watch 审批**。Watch 上选择允许一次或拒绝，iPhone 把决定提交到原 DSH 请求。Watch 提交窗口为 60 秒，仍可从 iPhone 处理或撤回。网页、系统相簿、闹钟、JavaScript 插件以及工具内二次确认继续在 iPhone 处理。

工具等待、执行和终止阶段来自当前账户及工作区的实时会话。切换会话、事件流断开、取消或关闭同步会撤回待处理的 Watch 审批。转交有效期与原 DSH 请求独立，后台审批队列在此宿主关闭。Watch 回执确认 iPhone 已接受这个决定供原请求提交，最终执行进度仍由 DSH 发布。

通用 Watch 配置通过完整的 arm64 iOS 和 watchOS 模拟器构建。已核对嵌入的 Watch App、配套 iPhone 标识及两端协议符号。iPhone 17e 的通用 App 界面实测同步默认关闭、启用后显示系统未配对状态、冷启动后恢复关闭。六项 Watch 协议 XCTest 通过。配对安装及真实模型工具的手表决定回传仍待验证。

```sh
bash scripts/smoke-verification-progress-control-ios.sh <booted-unpaired-iPhone-UDID> \
  <Debug-Watch-profile-DSHVerification.app> --watch-unpaired
```

## 构建与验证

使用 SwiftPM 测试回执关联、缓存更新、过期、撤销和重放校验。`Examples/WatchCompanionSmoke` 提供配套 iPhone 和 Watch 界面，用示例审批验证操作，不需要模型或凭据。示例部署目标为 iOS 17 和 watchOS 10。

```sh
swift test --filter DSHWatchSupportTests
xcodebuild -scheme DSHWatchSupport -destination 'generic/platform=watchOS' CODE_SIGNING_ALLOWED=NO build

# 以下命令需要 XcodeGen 2.49.1 或更新版本在 PATH 中
bash scripts/smoke-watch-companion-ios.sh --build-only
bash scripts/smoke-watch-companion-ios.sh --unpaired '<已启动的 iPhone 模拟器 UDID>'
bash scripts/smoke-watch-companion-ios.sh --paired '<已配对且启动的 iPhone 模拟器 UDID>' '<已配对且启动的 Watch 模拟器 UDID>'

# iPhoneOS 无签名编译
out="$PWD/.artifacts/watch-companion-example"
mkdir -p "$out"
cp -R Examples/WatchCompanionSmoke/{Phone,Watch,Shared,project.yml} "$out/"
xcodegen generate --spec "$out/project.yml" --project "$out"
xcodebuild -project "$out/DSHWatchCompanionSmoke.xcodeproj" -scheme DSHWatchPhoneSmoke \
  -destination 'generic/platform=iOS' -derivedDataPath "$out/build" CODE_SIGNING_ALLOWED=NO build
```

运行配对脚本前，在 Xcode 安装兼容的 watchOS 模拟器运行时并配对 iPhone 和 Watch，启动二者。脚本保留系统配对，避免覆盖已安装的同名示例，只卸载本次安装的测试 App。Debug 模拟器示例使用独立 UUID 发出模拟审批，分别验证允许一次和拒绝。通过条件包含 Watch 收到会话进度和审批、收到同一审批的 iPhone 回执、iPhone 只收到一次匹配的决定，以及 Watch 收到最终进度并清除待审批项。两个设备分别写出 JSON 供核对。 [Apple 安装模拟器运行时](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components) · [Apple 配对现有模拟器](https://help.apple.com/xcode/mac/current/en.lproj/devc98049be4.html)

- Xcode 27.2（27B52）下六个 XCTest 通过。使用 watchOS 27.2 SDK 编译了 `arm64` 和 `arm64_32`。通用 iPhoneOS 无签名构建通过，产物的 `PlugIns` 内含 Watch App，`WKCompanionAppBundleIdentifier` 指向示例 iPhone App。
- 独立配套示例的 iOS 和 watchOS 27.2 Simulator App 均已构建并通过 `codesign` 校验，嵌入的 Watch 可执行文件确认为 `WATCHOSSIMULATOR` arm64。iPhone 17e 的 iOS 26.3.1 模拟器上实际启动配套 iPhone App，确认 `WCSession` 返回 `unpaired`，进度发布与审批发起均被拦截，测试结束后示例已卸载。
- 本机缺少 watchOS 模拟器运行时、已配对的模拟器及可供调试的 Apple Watch。配对脚本在环境检查处退出。Watch 展示、实时决定回传、后台传输和低版本组合安装仍待实测。 [Apple Watch 项目设置](https://developer.apple.com/documentation/watchos-apps/setting-up-a-watchos-project)
