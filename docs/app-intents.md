# App Intents 与快捷指令

`DSH Verification` 验证宿主提供三个前台操作。`Conversations` 打开原有对话区域。`Open Mini App` 通过已安装 Mini App 的稳定 ID 打开同一宿主内的离线查看器。实体查询只返回该宿主安装的应用。执行时重新校验 ID 和安装状态，并从已安装快照读取显示名称。

`Open Bot` 打开当前账号和工作区的指定 Bot 私聊。系统依据 Bot 名称查找，例如 “Open Bot Research in DSH Verification”，并保存该 Bot 的 UUID。宿主建成 Bot 后刷新快捷指令参数。实体查询通过 `DSHBots.storedBots` 读取本机中的账号和工作区副本，调用时再次校验 UUID。宿主连接本机 DSH 后打开所选私聊，等待用户继续操作。 [Fish Pocket 固定版本](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/app/DshIOS/AppShortcuts.swift#L18-L27) · [Apple 实体查询](https://developer.apple.com/documentation/appintents/entitystringquery)

验证 App 最低支持 iOS 17。iOS 26 之前使用 `openAppWhenRun`，iOS 26 起使用 `supportedModes` 的即时前台模式。三个操作都要求设备认证。各宿主可沿用同样的接线，将意图接到自己的导航和当前账号的存储。 [Apple 运行模式](https://developer.apple.com/documentation/appintents/configuring-the-runtime-behavior-of-your-app-intents) · [Apple 快捷指令](https://developer.apple.com/documentation/appintents/appshortcutsprovider)

## 模拟器验收

按照仓库构建说明生成并编译 `DSHVerification`，选用一台已启动的模拟器。设定 `DSH_SIMULATOR` 为设备 UUID，`DSH_VERIFICATION_APP` 为 Debug `.app` 的路径。

```sh
run_id=$(uuidgen)
xcrun simctl install "$DSH_SIMULATOR" "$DSH_VERIFICATION_APP"
xcrun simctl launch --terminate-running-process "$DSH_SIMULATOR" dev.dshruntime.verification --dsh-intents-smoke "$run_id"
container=$(xcrun simctl get_app_container "$DSH_SIMULATOR" dev.dshruntime.verification data)
plutil -p "$container/Documents/DSHIntents-$run_id.json"
```

等待报告生成。检查安装实体查询、有效路由、离线页面渲染、返回对话区域、非法 ID 和删除后的旧引用。这个验收从 App 内调用意图执行方法。系统捷径入口和 Siri 语音调用需要在对应系统界面单独验收。

2026 年 12 月 13 日在 iPad Pro 13 英寸（M5）与 iPadOS 26.3 系列模拟器上通过上述六项检查。iPhoneOS 和 iOS Simulator 的 arm64 构建均提取了两个操作及快捷指令元数据，iPhoneOS 产物为无签名编译。

在单独的模拟器测试安装中，用启用了小组件配置的 Debug 产物运行本机 Bot 流程。测试标记为此次运行分配独立账号和工作区，端口供模拟器初始化使用。

```sh
swift test --filter BotRoutingTests/testStoredBotLookupWithoutClientRequiresCurrentAccountAndWorkspace
bundle=$(plutil -extract CFBundleIdentifier raw -o - "$DSH_VERIFICATION_APP/Info.plist")
run_id=$(uuidgen)
xcrun simctl install "$DSH_SIMULATOR" "$DSH_VERIFICATION_APP"
container=$(xcrun simctl get_app_container "$DSH_SIMULATOR" "$bundle" data)
support="$container/Library/Application Support"
mkdir -p "$support"
( set -o noclobber
  printf '{"id":"%s","port":49152}\n' "$run_id" > "$support/DSHControlProgressFixture.json"
) && xcrun simctl launch --terminate-running-process "$DSH_SIMULATOR" "$bundle" --dsh-bot-intent-smoke "$run_id"
```

等待 `Documents/DSHBotIntent-<run_id>.json` 出现，再用 `plutil -p` 查看报告。检查冷启动前的实体查询、同名 Bot 识别、拒绝其他工作区、最新请求胜出和真正打开所选私聊。此测试从宿主调用 AppIntent，Siri 语音和系统快捷指令入口单独验收。

2026 年 12 月 14 日，iPad Pro 11 英寸（M5）的 iPadOS 26.3.1 模拟器完整宿主通过七项。Xcode 提取了 Bot 实体、搜索查询和两条快捷指令短语。

同日，iPadOS 26.3.1 模拟器的系统「快捷指令」成功点按独立签名测试副本中的命名 Bot。XCTest 确认宿主进入前台，原对话界面显示所选 Bot 的确切 DSH 会话 UUID。Siri 语音和签名真机待验收。
