# iOS 预审 DSH npm 插件

宿主可以随 App 发布经过源码审查、固定版本的原版 DSH 插件。当前支持 `@xrn1997/dsh-session-delete@0.14.1` 的会话回收站只读列表。运行时保留原始 `lib/index.js`，使用 DSH 锁定的 Cordis `4.1.0` 挂载原版 `apply`，在一次性的 Node Worker 内调用插件注册的 GET `/api/dsh-session-delete-api/list`。 [npm 发布](https://www.npmjs.com/package/@xrn1997/dsh-session-delete/v/0.14.1)

宿主通过 `bundledPlugins()` 获取清单，使用 `changeBundledPlugin(_:action:)` 处理安装、启用、升级、停用和卸载。安装只选择当前 App 已经包含的发布，升级同样来自后续 App 包。宿主显示 `inspection == "session-trash-list"` 的入口，由用户主动调用 `inspectBundledPlugin(_:)`。插件只收到账户内当前工作区回收站的会话 ID、创建时间和事件数量。列表最多返回 200 项，超出时返回 `truncated`。移动、恢复和永久删除仍使用 [会话回收站 API](session-trash.md)，其中永久删除要求用户确认具体会话。

Worker 的 Cordis 服务只保留预审 GET 处理器。调用在内存中发生，应用没有为插件开放 HTTP 监听。Worker 无网络、子进程、原生扩展加载和工作区文件 API，空临时目录只允许运行该回收站列表所需的路径状态检查。运行时在启动 Worker 前校验入口 SHA-256，并限制运行时间和记录数。应用保存启用状态，应用重启后可以重新运行相同版本。Worker 采取纵深防护，分发方仍需要审查代码和包的依赖。App Store 发行按 2.5.2 使用随 App 一起分发的代码。 [Apple 审核指南](https://developer.apple.com/app-store/review/guidelines/#software-requirements)

移动端用自己的会话日志和工作区授权。插件只读桥接不提供桌面 JSONL/Zstd 日志、原插件的删除或恢复路由、React 界面、删除时间和可释放磁盘空间。桌面 `@deepseek-ai/dsh-plugin-manager@0.2.2-rc.5` 依赖 `loader`、`profileContext` 及桌面包管理命令。设备端不下载、安装或执行任意 npm 插件。 [DSH 上游市场说明](https://github.com/deepseek-ai/deepseek-harness/blob/master/docs/user/guide/plugin-market.md)

## 构建与开发

[预审发布清单](../tooling/reviewed-plugins/catalog.json) 固定包名、版本、npm SHA-512、入口、许可、通知文件和获准操作。当前原版包的 npm `gitHead` 为 `8c00fa6f97c483929f5fff870f290170642f1c6a`，随 App 保留 Apache-2.0 的 `LICENSE` 和 `THIRD_PARTY_NOTICES.md`。构建脚本从 npm 取固定归档，验证完整性，仅提取声明文件并记录 SHA-256。插件归档的生命周期脚本不会执行。

开发者可以在清单增加符合已支持操作和 Cordis 服务契约的版本或包。现有桥接要求可独立加载的 ESM 入口，且不带运行时或可选 npm 依赖。要支持新的操作或服务，先审查实际入口、所需 API 和数据读写，再实现相应的 Cordis 服务、宿主界面、授权规则和回归测试。一个清单条目只托管一个精确版本。

安装固定 Node、准备 NodeMobile 和 pnpm 后，可在项目根目录执行以下命令。已有对应 npm 归档缓存时可加 `DSH_REVIEWED_PLUGINS_OFFLINE=1`。缓存默认位于 `.artifacts/reviewed-plugin-cache/`。

```sh
mkdir -p .artifacts/reviewed-plugins-check
DSH_INCLUDE_REVIEWED_PLUGINS=1 \
  scripts/stage-ios-engine.sh "$PWD/.artifacts/reviewed-plugins-check/Engine"
DSH_TEST_REVIEWED_ENGINE="$PWD/.artifacts/reviewed-plugins-check/Engine" \
  node --test engine/test/reviewed-plugins.test.mjs
```

构建机 macOS 的完整 Engine 测试使用合成会话和本地存储，执行真实 Cordis 插件入口。已验证安装和启用、运行时重开前后、工作区及账号隔离、读取期间日志字节不变、原生恢复后的空列表、显式删除确认、停用、卸载及修改过的入口字节被拒绝。该测试不需要模型服务、网络连接或签名设备。
