# iOS 端内离线 pnpm

宿主可使用内嵌 NodeMobile 的 Worker 运行官方 pnpm `11.28.5`。目前提供宿主预审并随 App 打包的 SPDX 许可证标识数据包 `spdx-license-ids@3.0.22`。安装使用真实的 pnpm `install --offline --frozen-lockfile --ignore-scripts` 和随包内容寻址存储。运行时校验两个 JSON 数据文件的 SHA-256，再将它们写入当前账号的存储。宿主可以列出、安装、查询、移除和重新安装。安装状态跟随账号保留。

宿主确认后调用 `DSHClient.installOfflinePackage("spdx-licenses")`。用 `offlinePackages()` 读取可用状态和清单，用 `readOfflinePackageAsset("index.json", packageID: "spdx-licenses")` 读取当前标识，用 `deprecated.json` 查询废弃标识。宿主确认后可以调用 `removeOfflinePackage("spdx-licenses")`。示例 App 带有安装和移除确认以及标识列表。工作区、模型工具和终端不接收这个安装入口。 [Swift 接口](../Sources/DSHRuntime/DSHOfflinePackages.swift) · [独立示例](../Examples/OfflinePnpmSmoke/OfflinePnpmApp.swift)

包名、版本、锁文件、存储和 pnpm 参数由宿主版本固定。运行时关闭常用网络和子进程 API，禁用原生扩展加载及安装脚本，限制 Worker 时长和内存。安装目录和依赖副本仅在账号私有临时目录中，清理后只保留校验通过的 JSON。新增软件包及版本需要宿主审查后随 App 更新。本入口不提供任意 npm 注册表、工作区锁文件、已下载 JavaScript 执行或完整的 pnpm 命令行。交付方仍需依据实际 App 行为核对 App Store 审核规则。 [pnpm 安装参数](https://pnpm.io/cli/install) · [pnpm 配置](https://pnpm.io/settings) · [Apple App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/)

## 构建与验收

在已配置 Node.js `24.23.0`、XcodeGen 和 `Vendor/NodeMobile.xcframework` 的仓库根目录执行下列命令。首次构建可以在 Mac 上获取 NPM 官方包并预热单独的存储。后续设置 `DSH_IOS_PNPM_OFFLINE=1` 后复用 `.artifacts/pnpm-cli-11.28.5` 中的归档和存储，不下载此包。`DSH_INCLUDE_OFFLINE_PNPM=1` 为自有宿主启用引擎的可选资源，资源未打包时接口返回 `available = false`。 [NodeMobile 构建](node-ios.md) · [依赖锁](../tooling/offline-pnpm/pnpm-lock.yaml) · [第三方许可](../tooling/offline-pnpm/NOTICES.md)

随包的 pnpm v11 存储包含内容目录 `files` 和索引 `index.db`。构建会检查资源中的符号链接，并在临时副本上验证离线安装，让验证过程产生的项目链接留在临时目录。

```sh
stage="$PWD/.artifacts/offline-pnpm-test"
scripts/stage-ios-pnpm.sh "$stage"
DSH_TEST_OFFLINE_PNPM_BUNDLE="$stage" node --test engine/test/offline-pnpm.test.mjs
scripts/smoke-offline-pnpm-ios.sh <simulator-UDID>
scripts/smoke-offline-pnpm-ios.sh --device-build
```

在 iPhone 17e 的 iOS 26.3 模拟器通过 7 项验收，覆盖确切版本、离线安装和读取、参数和路径限制、账号隔离与持久化、移除和重新安装。已生成无签名 arm64 iPhoneOS 验证包。

## 上游 DSH 独立 CLI

当前 DSH 引擎直接加载官方 `0.2.2-rc.5` 智能体、会话及 ACP 等模块，Swift 宿主通过 RPC 和 ACP 调用。宿主还可单独选择随包的官方 `@deepseek-ai/dsh` CLI 诊断，其中三个固定命令使用官方 CLI 运行。 [官方 CLI 诊断](official-cli-and-ds-bot-ios.md) · [Swift 宿主接入](host-integration.md)
