# iOS 端内技能包管理器

宿主允许用户配置受信任发布者、刷新发布目录、预览安装或升级范围，并在 DSH 的账号与项目作用域内管理版本。一个发布包可包含多个技能、提示模板、JSON Schema、YAML 示例、CSV 数据和其他已支持的文本引用。DSH 可以读取这些引用，工具调用沿用原有审批。 [技能包结构](skill-packages.md) · [发布目录格式](skill-catalog.md)

## 管理流程

1. 在验证 App 打开技能包管理页，填写发布者的 HTTPS 目录地址和经独立渠道核对的 Ed25519 公钥（Base64）。
2. 刷新目录，选择一个或多个包，打开预览。预览列出实际要改动的版本，包括传递依赖。确认后，全部改动通过 DSH 的一次事务写入。
3. 可从「已安装」启用、停用或删除单个包。新安装项默认停用，升级保留启用状态。依赖约束针对已安装版本。要删除共享依赖，先删除或升级仍引用它的包。多个包共享相同旧版本依赖时，可以选中它们一并升级。
4. 预览页可将签名目录和对应原始包集合导出为一个 JSON 文件。用「导入签名包集合」从文件选择并预览，可在离线时完成确认与安装。导入时验证发布者签名、有效期、目录修订和每份包的字节摘要。接收方需要配置同一受信任发布者。

## 发布和接入

目录和包都使用版本 1 格式。依赖项为可选 `dependencies` 数组，每项包含 `id` 与正整数 `version`。目录的条目和签名摘要指向的包必须声明相同的依赖列表。一次操作最多解析八个包，所有依赖均固定到确切版本，安装在同一账号或项目范围。

```json
"dependencies": [{"id": "report-schema", "version": 2}]
```

比如 `report-workflow` 提供报告指导与模板，`report-schema` 提供 `schemas/report.json`、`references/fields.csv` 和 `references/example.yaml`。两份包可独立发布，安装报告流程时一起固定引用。升级必须增加版本，已安装记录保存目录身份和包摘要。

```swift
_ = try await publisher.refresh()
let plan = try await publisher.preview(packageIDs: ["report-workflow"], using: client)
// 宿主展示 plan.releases，经用户确认后调用。
try await publisher.apply(plan, using: client)
```

将 `publisher.stage(plan)` 返回的集合通过 `archive()` 导出。接收时使用 `DSHSkillPackageTransfer(archive:)`，并调用 `preview(transfer:using:)`。确认后通过 `apply(_:using:transfer:)` 应用。现有的单包安装和升级接口仍适用于原有格式。使用本管理器安装的发布版本通过其所属目录预览升级。主 App 中的界面示例见 [VerificationPackagesSection.swift](../Examples/VerificationApp/App/VerificationPackagesSection.swift)。

该路径接受包内的文本和数据引用，拒绝归档中的脚本字段与可执行资源类型。通用 pnpm/npm 安装、生命周期脚本及下载的 JS 或原生插件执行仍属于独立能力。发行宿主根据实际目录和权限实现核对 Apple 的软件要求与第三方软件规则。 [Apple App Store 审核规则](https://developer.apple.com/app-store/review/guidelines/)

## 验证

```bash
node --test --test-name-pattern 'applies catalog skill|installs scoped SKILL' engine/test/runtime.test.mjs
bash scripts/smoke-skill-package-manager-ios.sh <iPhone-simulator-UDID>
```

独立样例使用回环签名发布者和内嵌 DSH。报告覆盖依赖解析、签名归档离线安装和重装、真实 DSH 技能注册、数据资源读取、版本联动和启用状态保留、旧预览和目录回退、包字节篡改，以及签名归档带有脚本字段时的拒绝。请求日志逐个检查同一版本的发布包只从服务器下载一次。

2026-12-13 在 iPhone 17e 的 iOS 26.3.1 模拟器上通过十项。Node 集成也验证了经 DSH 审批读取安装后的 JSON Schema。独立样例的安装与删除走回环 DSH 接口，生产发布者和签名真机尚未实测。
