# 在线 Mini App 目录

完整验证 App 在「小应用」工作室提供目录入口。设置发布端点、发布者公钥和通用链接域后刷新，可查看签名目录中的名称、版本、简介及年龄分级。选择安装或更新会先显示确认。已安装列表可以打开通过年龄门槛的页面，也可以移除本机安装。目录中的代码沿用 Swift 运行时的离线 WebKit 容器。

## 宿主接入

```swift
let source = try DSHMiniAppCatalogSource(
    endpoint: catalogURL,
    signingKey: publisherPublicKey,
    universalLinkOrigin: associatedHTTPSOrigin,
    cacheDirectory: appPrivateCache
)
let catalog = try await source.refresh()
let review = try await source.preview(id: selectedID, accountID: currentAccountID, viewerAge: currentAge)
// 在界面显示 review.entry 与 review.installedVersion，并在用户确认后读取当前的账号和年龄。
try await source.install(review, accountID: currentAccountID, viewerAge: currentAge)

// 在宿主收到通用链接或用户点按目录条目时使用同一路由判断。
if let route = try await source.route(for: incomingURL, viewerAge: currentAge) {
    let store = try await source.installationStore(for: currentAccountID)
    let viewer = try await DSHMiniAppViewer.open(route, store: store)
    // 宿主保留 viewer 并显示其 webView。
}
```

`cached()` 可离线读取尚在有效期内的已验签目录。已下架的安装仍可在本机列表中管理和移除。示例从当前目录和账号年龄条件核对入口。各发布者和账号拥有独立的安装位置，本机工作室使用自己的安装目录。

## 发布格式

服务提供 JSON 外层 `payload` 和 `signature`，字段均用 Base64 编码。发布端用 Ed25519 对原始 `payload` 字节签名。正文包含 `kind: "dsh-mini-app-catalog"`、`formatVersion: 1`、单调递增的正整数 `revision`、UTC Unix 秒 `expiresAt` 和 `entries`。

每个条目包含与归档一致的 `manifest`、`summary`、`minimumAge`、`universalLink`、相对目录地址 `archive` 和归档小写十六进制 `sha256`。`universalLink` 采用宿主固定的 HTTPS 域和 `/dsh-mini-apps/<id>` 路径。`archive` 指向同源的 `.json`，正文是 `DSHMiniAppPackage.archive()` 的输出。目录上限 256 KiB，每份归档上限 10 MiB。

发布端应为任何正文变更增加修订号。运行时验证签名、过期、回退和同修订内容变更，在下载前后复核当前目录，在发布文件前复核安装状态。宿主更换账号、发布者或已有版本后，需要重新预览。上线端点使用 HTTPS。明确限定的回环 HTTP 用于本机合成夹具。

向用户分发时，由宿主提供 Associated Domains 和关联文件，用该 API 处理传入的通用链接。目录中的年龄信息由发布者签名，`viewerAge` 由宿主的账号或年龄声明流程提供。产品上架还需要其实际发布目录的内容过滤、举报处理及用户管理。 [Apple 审核指南 4.7](https://developer.apple.com/app-store/review/guidelines/#third-party-software) · [Apple 关联域](https://developer.apple.com/documentation/xcode/supporting-associated-domains)

## 本地验证

```bash
DSH_MINI_APP_OFFLINE=1 bash scripts/smoke-mini-apps-ios.sh <simulator-UDID>
```

脚本启动使用临时 Ed25519 密钥的回环目录。iPad Pro 11 英寸（M5）模拟器通过全部 29 项检查。新增的目录用例覆盖验签、预览、安装、升级、实际 HTML 与 JS 渲染，以及过期、回退、账号切换、年龄门槛和篡改拒绝。夹具核对归档请求次数，离线页面和重定向目标均未收到请求。真正发布域、系统通用链接交接和产品内容运营流程待独立验收。

完整验证 App 装在模拟器后，可运行 `bash scripts/smoke-mini-app-catalog-ui-ios.sh <simulator-UDID>`。iPhone 17e 的 XCTest 已从工作室打开目录，验证未填写年龄时安装停用，声明年龄后确认安装、打开离线页面和删除。回环服务只记录一次所选归档下载。
