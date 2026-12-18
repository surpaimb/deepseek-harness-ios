# Capacitor 8 接入示例

使用 npm 发布版的 Capacitor 项目先按 [iOS 接入指南](../../docs/ios-integration.md) 链接 `DSHLocalRuntime`。在 iOS 的 Capacitor 插件中持有运行时，通过 ACP 转发回复增量、工具审批和会话恢复，WebView 负责现有界面及用户交互。

## 源码构建示例

`CapacitorDSHPlugin.swift` 把内嵌 DSH 接到 Capacitor 8。`nativeDsh.ts` 提供 WebView 的类型定义和文本增量解析。Swift 示例加入宿主的 iOS App target，TypeScript 示例加入宿主的手机前端。

## 原生初始化

1. 在 Xcode App target 添加本仓库的 Swift Package 产品 `DSHRuntime`。参照 `../VerificationApp/project.yml` 将同版 `NodeMobile.xcframework` 嵌入并签名，把打包后的 `Engine` 文件夹完整加入 Bundle，并在 bridging header 声明 `node_start`。生产包随 App 分发已构建的引擎及依赖。
2. 在原生层用当前账号的稳定标识分配该账号的工作区和运行数据目录。两者应是 Application Support 内彼此独立的目录。宿主先创建工作区，再为整个 App 进程创建单个 `DSHEmbeddedRuntime`。多个窗口共用该实例。
3. 在自有 `CAPBridgeViewController` 的 `capacitorDidLoad()` 注册插件。配置由宿主的 Swift 代码从 Keychain 或宿主模型授权服务读取，WebView 调用 `start()` 只发起初始化。

```swift
import DSHRuntime

// workspace、privateData 及 modelConfiguration() 由宿主当前账号提供。
let runtime = DSHEmbeddedRuntime(
    engineScript: Bundle.main.bundleURL.appendingPathComponent("Engine/main.mjs"),
    dataDirectory: privateData,
    nodeEntry: { argc, argv in node_start(argc, argv) }
)
let localDSH = CapacitorDSHPlugin(runtime: runtime, workspace: workspace) {
    try await modelConfiguration()
}
bridge?.registerPluginInstance(localDSH)
```

保留原生 `localDSH` 实例。在登出、切换账号或更换模型时先调用 `await localDSH.invalidateAccount()`。事件立即停止，旧插件拒绝新的调用，并尝试取消旧账号本进程所发起的会话。此样例的引擎对一个 App 进程只初始化一个账号和模型配置，新配置在重开 App 后初始化。生产代码还应清除 WebView 内属于原账号的列表、内容和事件订阅。

需要在同一进程切换账号时，用 `CapacitorDSHPlugin(runtime:scopeLoader:)`。`scopeLoader` 从宿主当前可信账号取模型配置，返回 `DSHRuntimeScope`，其中 `id` 为稳定的账号摘要，`workspace` 为该账号的专用目录。切换前先 `try await invalidateAccountAndWait()`，再更新宿主账号和前端显示。关闭失败时，本机入口保持关闭，直到 App 重启。可切换模式的 `start()` 返回 `scopeToken`，前端在每次后续调用中附带该值，并按该值核对 `dshEvent` 和 `dshStreamEnded`，退出账号时清除旧订阅和数据缓存。模型 Key 始终留在原生层，运行时关闭旧账号后会吊销其本地客户端令牌。

## 前端调用

先建立事件监听器，再打开事件流。`start()` 和 `subscribe()` 调用成功后可创建会话。已知本机会话 ID 时，用 `history({ sessionId, offset, limit })` 补齐历史、`resume({ sessionId })` 恢复，再启用发送。首次进入时用 `list()` 获得当前账号的持久化会话。

```ts
import { nativeDsh, nativeDshTextDelta } from './nativeDsh';

const events = await nativeDsh.addListener('dshEvent', event => {
    const delta = nativeDshTextDelta(event);
    if (delta) renderDelta(delta);
    if (event.method === 'approval/request') showApproval(event);
});
const ended = await nativeDsh.addListener('dshStreamEnded', showDisconnected);
await nativeDsh.start();
await nativeDsh.subscribe();
const { sessionId } = await nativeDsh.create();
await nativeDsh.prompt({ sessionId, text: '读取并概括 sample.txt。' });
// 用户在卡片上确认后才调用 approve。
// await nativeDsh.approve({ sessionId, requestId, decision: 'allowed-once' });
// await nativeDsh.cancel({ sessionId });
// 视图退出时取消订阅并清理对应的监听器。
// await nativeDsh.unsubscribe();
// await Promise.all([events.remove(), ended.remove()]);
```

`renderDelta`、`showApproval` 和 `showDisconnected` 使用宿主原有呈现方式。断开时从 `history` 读取缺失的持久事件，重新 `subscribe()` 后服务器会重放仍待处理的审批。与 `prompt`、`approve` 的结果比对时使用会话和请求标识，网络恢复时避免自动重复提交。事件 `session.event` 是持久化序列，`session.assistant-stream` 是当前模型尝试的临时增量。按会话和 `attemptId` 保存临时文本，用 `revision`／`index` 校验次序，并在相应的持久事件到达后用其内容替换临时文本。
