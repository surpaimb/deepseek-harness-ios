# iPhone 和 iPad 离线运行时验收

验证 App 的 Debug 构建可用 `--dsh-device-runtime-smoke <UUID>` 启动独立的运行时夹具。`--dsh-device-runtime-phase create` 在 App 进程中启动随包 NodeMobile 和官方 DSH，创建合成工作区和会话，记录会话工作目录。`--dsh-device-runtime-phase resume` 使用同一 UUID 在新 App 进程中找回会话，验证持久日志和原工作目录。每个阶段还用内嵌终端读取合成文本，核对工作区越界和字节上限，并关闭本次运行时的账户作用域。

夹具全程使用本机回环和合成数据。DSH 初始化所需的模型认证字段使用合成标记。会话、终端和文件操作无需表单、模型提示或服务端 fixture。报告记在应用容器的 `Documents/DSHDeviceRuntimeSmoke/<UUID>/create.json` 和 `resume.json`，仅包含检查名、结果、运行时版本、运行 UUID 和失败阶段。跨进程恢复用的会话标识保存在私有应用数据目录中。

## 已签名设备

使用配置好的 Apple Development 身份和包含该硬件的配置描述文件构建 `dev.dshruntime.verification` 的 iPhoneOS Debug 产物。脚本检查签名证书、描述文件、设备覆盖及内嵌夹具。设备已连接、解锁并允许 Developer Mode 后，脚本安装验证 App 并分两次启动，用 CoreDevice 导出报告。 [Apple 开发者模式](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device) · [Apple 开发配置描述文件](https://developer.apple.com/help/account/provisioningprofiles/create-a-development-provisioning-profile/)

核心设备配置包含官方 DSH、Node、Python、FFmpeg、Git、Bot 和 Mini App 运行时。它使用宿主的普通开发描述文件。分享扩展和进度小组件在完整配置中构建，使用启用了对应 App Groups 的宿主和扩展描述文件。 [Apple App Groups 能力配置](https://developer.apple.com/help/account/identifiers/enable-app-capabilities/#enable-app-groups)

```bash
bash scripts/prepare-example-ios.sh --device-core
xcodebuild -scmProvider system -onlyUsePackageVersionsFromResolvedFile \
  -project Examples/VerificationApp/DSHVerificationDeviceCore.xcodeproj \
  -scheme DSHVerification -destination 'generic/platform=iOS' -configuration Debug \
  -derivedDataPath .artifacts/verification-device-core \
  DEVELOPMENT_TEAM="$APPLE_TEAM_ID" CODE_SIGN_STYLE=Automatic build
app="$PWD/.artifacts/verification-device-core/Build/Products/Debug-iphoneos/DSHVerification.app"
scripts/smoke-example-device-ios.sh "$DEVICE_UDID" "$app" --verify-only
scripts/smoke-example-device-ios.sh "$DEVICE_UDID" "$app"
```

指定 `--verify-only` 可以用配对设备的 provisioning UDID 提前核对签名和覆盖范围。安装后的报告位置由脚本打印。模型回环、用户授权交互、后台行为和真实服务各自需要验收。
