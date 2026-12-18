# Node.js 24.23.0 iOS 工具链

默认运行时要求 `process.versions.node` 精确为 `24.23.0`。Node.js 官方发行版提供源码和桌面构建。Fish Pocket 锁定源码使用的 `digidem/nodejs-mobile` 预编译 iOS 版本为 `24.20.0-0`。Digidem 经 CI 验证的 `24.22.0` 移植配方提供 iOS 设备与 Apple Silicon 模拟器切片的构建入口。该配方的 CI 通过了组合框架、模拟器启动及完整测试套件。项目以此配方的补丁和移植文件合成 `24.23.0` 源码。 [Node.js 发行版](https://github.com/nodejs/node/releases/tag/v24.23.0) · [Digidem 移植配方](https://github.com/digidem/nodejs-mobile/tree/5225fdc462fbe14abba6b6dcfbd3399086297c8b) · [Digidem iOS CI](https://github.com/digidem/nodejs-mobile/actions/runs/38722825925)

| 输入 | 确切版本 | SHA-256 |
| --- | --- | --- |
| Node.js 发布源码 | `v24.23.0`，Git 提交 `77ab945455a12bfcef0b1dc6c4a0b1dc6c76cee5` | `762120ef4b869f99a4225f6b5c469a6f62e103569b4888ae0f56da82e14b404e` |
| Node.js 补丁原始基线 | `v24.22.0`，Git 提交 `f14cd3aa7bf9ca8df2cc5b8bb14beb0f335b1d93` | `41f97cff2c666f1f8293dc5f85c65e8dd605c16b43fd9febd49ede32ee1e0329` |
| Digidem 移植输入 | `5225fdc462fbe14abba6b6dcfbd3399086297c8b` | `ecac542a3c9c261046815f7b62a5defc519e0090aafc3ccb682abfab1a0abf07` |

Node.js 和 nodejs-mobile 按 MIT 发布，Node.js 的捆绑依赖包含各自的许可。构建脚本保留 Release 源码的 `LICENSE`；分发宿主时随产物提供 `Vendor/NodeMobile-LICENSE.txt` 和实际打包依赖的声明。 [Node.js 许可证](https://github.com/nodejs/node/blob/v24.23.0/LICENSE) · [Digidem 许可说明](https://github.com/digidem/nodejs-mobile/blob/5225fdc462fbe14abba6b6dcfbd3399086297c8b/README.md#project-goals-and-license)

NodeMobile 的两个 arm64 切片均通过 V8 静态链接 Abseil `fd39cfa4670a1f7995ecf0247f04bda757384ad9`。打包将该修订的 Apache 2.0 许可及来源放入 `Engine/Licenses/NodeMobile-Abseil.txt`。 [上游依赖声明](https://raw.githubusercontent.com/nodejs/node/v24.23.0/deps/v8/third_party/abseil-cpp/README.chromium) · [随包文件](licenses/NodeMobile-Abseil.txt)

## 隔离构建

历史 npm 包的设备和模拟器框架均能检出构建机目录。建议在独立、无个人目录的环境里使用中性路径构建源码，复核调试信息与 OpenSSL 默认目录。打包前可运行下方初筛，仅输出每个切片的检查结果。该检查仅覆盖列出的路径模式。

```sh
for slice in Vendor/NodeMobile.xcframework/*/NodeMobile.framework/NodeMobile; do
  test -f "$slice" || exit 1
  if LC_ALL=C grep -aEq '/(Users|private/var/folders|home)/' "$slice"; then
    echo "Build path found in $slice" >&2
    exit 1
  fi
  echo "Checked $slice"
done
```

## 构建和测试

在 Windows 的 Git Bash 或 Linux 预检查源码。脚本校验三个归档，在完整的目标源码上应用运行时、构建和测试补丁，再打印移植补丁与新增文件的 Git tree hash。已有归档时可通过 `DSH_NODE_IOS_CACHE` 指定目录。可用 `DSH_NODE_IOS_WORK` 为一次新的准备或构建指定单独的工作目录。

```sh
bash scripts/build-node-ios.sh --prepare
```

移植补丁的冲突发生在 `test/parallel/parallel.status`。脚本核对参与合并的三个 Blob 标识，保留移动端规则和上游新增的 RISC-V 规则，沿用上游在 24.23.0 删除旧 ASan 例外的行为。官方源码压缩包缺少 GitHub CI 配置和 `.gitignore`，保留该压缩包的 README。无需执行配方中的仓库文档和工作流清理补丁。

Windows 的 Git Bash 源码预检查通过，确认 `src/node_version.h` 为 `24.23.0`。该次预检查的移植补丁与新增文件 Git tree 为 `c1c69c05d594d63db494bebd1a9506b06089e227`。此哈希描述的是 Git 移植索引，执行权限由解包平台决定。

在 Apple Silicon Mac 上，使用完整 Xcode（上游 CI 使用 macOS 26 runner，需安装 iOS 设备和模拟器 SDK）、Git、Python 3.12 和可访问源码的网络。运行：

```sh
bash scripts/build-node-ios.sh --build
```

`--build` 重新构建源树，使用保留 SQLite、ICU 等能力的 full 配置。脚本将 arm64 设备和 arm64 模拟器分别编译，再合为 `Vendor/NodeMobile.xcframework`。最终 App 负责嵌入和签名。该组合包适用于 Apple Silicon 模拟器。构建报告应记录 Xcode/SDK、`vtool -show-build` 平台与系统版本、架构和 XCFramework 的 SHA-256，随后在两个 iOS 环境用探针读取实际 `process.versions.node` 并运行 DSH 的会话验收。SDK 链接验证和真机签名需要分别记录。

优先验收模拟器时可执行 `bash scripts/build-node-ios.sh --build-simulator`，产物只包含 Apple Silicon 模拟器切片。随后若要构建双切片框架，将现有 `Vendor/NodeMobile.xcframework` 移到备份位置，再用新的 `DSH_NODE_IOS_WORK` 运行 `--build`。可通过 `DSH_NODE_IOS_CACHE` 复用已校验的归档。

本机使用 Xcode 27.2 和 iOS 27.2 SDK。Xcode 27.2 拒绝配方原有的框架部署目标 iOS 14.0。项目在框架链接阶段指定 iOS 15.0，并由嵌入框架的 App 负责最终签名。已生成设备和模拟器的 `arm64` 双切片，设备构建通过无签名链接，Node 和 DSH 会话已在模拟器运行。 [Apple 验收记录](verification.md)

| Mach-O 平台 | 最低 iOS | SDK | 本机框架二进制 SHA-256 |
| --- | --- | --- | --- |
| `IOS` | 15.0 | 27.2 | `e1cc634fde113aac8c9e50d96ce0c882a1573f29db73af38c582f0a5cbd37785` |
| `IOSSIMULATOR` | 15.0 | 27.2 | `110206280130e7d12e9bd44805f516ad1cc471f12dfbfc34f199a3b5d9f0f408` |

## 可选的 Digidem 24.20.0-0 兼容配置

宿主可显式接入 Digidem 官方的 full iOS 发行物。它对应移植配方 `7c55423d73`，包含 `ios-arm64` 和 `ios-arm64-simulator`。39,273,752 字节的 ZIP 经 SHA-256 校验，摘要为 `f97c5f368f5982fdc062b0f97d96d7696f94dbaf286fbd0d3c515b596088bca8`。发布标签对象自身未签名。GitHub 的不可变发行证明经证书链、DSSE 签名及 RFC 3161 时间戳验证，将该 ZIP 绑定到 `digidem/nodejs-mobile@v24.20.0-0`。 [Digidem 官方发行](https://github.com/digidem/nodejs-mobile/releases/tag/v24.20.0-0)

```sh
python3 scripts/stage-digidem-node-ios.py 24.20.0-0 .artifacts/node-mobile-24.20.0-0
bash scripts/smoke-digidem-node-ios.sh <booted-ipad-simulator-udid> .artifacts/node-mobile-24.20.0-0
```

暂存脚本在新的目录保留 `NodeMobile.xcframework`、上游头文件、Digidem 许可证、Abseil 许可及 `NodeMobile-release.json`。已有源文件时可用 `--archive` 和 `--license` 完全离线暂存。暂存会保留原始二进制和签名状态，再核对两个 Mach-O 切片的架构、平台、加载路径和摘要。两个切片均以 iOS 14.0 为最低版本、使用 SDK 26.5。模拟器切片含有效的 ad hoc 签名。设备切片由宿主在最终 App 内签名。默认 `Vendor/NodeMobile.xcframework` 继续供标准构建使用。

使用此版本的宿主需在 Xcode 链接暂存的 XCFramework，随包带上该目录的许可，并用 `DSHEmbeddedRuntime(engineScript:dataDirectory:nodeProfile:nodeEntry:)` 选择 `.digidem24_20_0`。引擎同时核对 iOS arm64、Node `24.20.0` 和移动修订 `24.20.0-0`。标准 JavaScript 暂存仍由桌面 Node 24.23.0 和现有依赖锁执行。 [Swift API](../Sources/DSHRuntime/DSHEmbeddedRuntime.swift) · [引擎版本校验](../engine/main.mjs)

iPad 模拟器通过实际 Digidem 二进制验证了默认配置拒绝该版本，显式配置能够启动引擎并重新打开账号范围内的会话。同版二进制另通过 SQLite、WebAssembly、回环模型回复及 DSH 会话持久化验收。设备切片通过 arm64 iPhoneOS 链接。

### 完整参考版本宿主

在 Apple Silicon Mac 使用 Xcode、XcodeGen、桌面 Node 24.23.0 和 Python 3.12 执行下列命令。宿主同时嵌入 Digidem NodeMobile 24.20.0-0、FFmpeg 9.0.2 和 python.org 的 CPython 3.15.2，包含完整 Verification 的共享扩展和小组件。暂存脚本每次核对原始 Node 二进制和许可摘要。可通过 `DSH_DIGIDEM_NODE_ARCHIVE` 和 `DSH_DIGIDEM_NODE_LICENSE` 提供本地下载的 ZIP 及许可文件。参考工程和 Python、引擎资源均使用单独路径，可以与默认工程同时保留。 [FFmpeg 构建和分发说明](ffmpeg-ios.md) · [CPython 许可证](https://docs.python.org/3.15/license.html)

```sh
bash scripts/prepare-example-ios.sh --fish-pocket-reference
xcodebuild -project Examples/VerificationApp/DSHVerificationFishPocketReference.xcodeproj \
  -scheme DSHVerification -configuration Debug -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath .artifacts/verification-fish-pocket-reference-simulator \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Examples/VerificationApp/DSHVerificationFishPocketReference.xcodeproj \
  -scheme DSHVerification -configuration Debug -destination 'generic/platform=iOS' \
  -derivedDataPath .artifacts/verification-fish-pocket-reference-iphoneos \
  ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build

app=.artifacts/verification-fish-pocket-reference-simulator/Build/Products/Debug-iphonesimulator/DSHVerification.app
bash scripts/smoke-example-ios.sh <simulator-UDID> "$app"
DSH_NODE_MOBILE_VERSION=24.20.0-0 DSH_FFMPEG_VERSION=9.0.2 DSH_CPYTHON_VERSION=3.15.2 \
  bash scripts/smoke-verification-native-media-ios.sh <simulator-UDID> "$app"
```

包内 `Engine/Licenses/` 收录 Digidem 的 Node LICENSE、Abseil 许可及其来源清单。`Frameworks/DSHFFmpeg.framework/Licenses/` 提供 LGPL 2.1、上游许可说明和源码归档摘要。`PythonResources/Licenses/` 提供 CPython 的 PSF 许可及 python.org iOS 构建来源。 [Digidem Node 24.20.0 的 Abseil 来源](https://raw.githubusercontent.com/nodejs/node/v24.20.0/deps/v8/third_party/abseil-cpp/README.chromium)

iPhone 17 Pro Max 模拟器从参考版 App 读到 NodeMobile 24.20.0-0，实际执行 CPython 3.15.2、FFprobe 9.0.2 和 FFmpeg 转换，覆盖批准、拒绝和撤销文件访问。arm64 iPhoneOS 的参考版通过无签名构建和链接。

相同模拟器上的参考版和默认版均通过七阶段 DSH 回归。回归覆盖流式回复、工具审批、进程关闭后的会话恢复、账号作用域隔离、官方 Headless 任务重开、Bot 会话续跑和图片历史恢复。参考版使用锁定的离线 pnpm 引擎依赖，默认版继续使用 npm 锁和 NodeMobile 24.23.0-0。
