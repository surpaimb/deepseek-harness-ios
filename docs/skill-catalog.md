# 在线技能目录

宿主为每个可信发布者配置目录地址和 32 字节 Ed25519 公钥。目录通过 HTTPS 提供。发布者把原始 UTF-8 JSON 作为 `payload`，用对应私钥签名，并把负载和签名分别用标准 Base64 放进 JSON 外层。客户端验签后才显示条目。 [Apple CryptoKit 签名](https://developer.apple.com/documentation/cryptokit/curve25519/signing)

```json
{
  "formatVersion": 1,
  "revision": 1,
  "expiresAt": 1798761600,
  "entries": [
    {
      "id": "workspace-notes",
      "version": 1,
      "title": "Workspace Notes",
      "summary": "Read workspace notes selected by the user.",
      "archive": "packages/workspace-notes-1.json",
      "sha256": "<64 lowercase hexadecimal characters>"
    }
  ]
}
```

`expiresAt` 使用 UTC Unix 秒。每次发布目录变更递增 `revision`。`archive` 相对于目录文件所在路径，使用同一服务器上的 JSON 技能包。摘要按原始文件字节计算。技能包格式以及创建和导出接口见[技能包说明](skill-packages.md)。

```swift
let source = try DSHSkillCatalogSource(
    endpoint: publisherIndexURL, signingKey: pinnedPublicKey, cacheDirectory: hostCacheDirectory
)
let catalog = try await source.refresh()
guard let entry = catalog.entries.first(where: { $0.id == selectedID }) else { return }
try await source.install(entry, using: client)
```

宿主显示发布者及选中条目的信息，经用户选择后调用 `install` 或 `upgrade`。使用宿主进程自己的缓存目录，已验证目录可在有效期内离线查看。重复刷新拒绝旧版本和同修订不同内容。缓存丢失或损坏后，首个可验证的目录恢复修订基线。下载拒绝重定向与路径越界，并核对摘要、技能包 ID 和版本。安装沿用 DSH 技能包校验，默认禁用，启用和卸载使用现有技能接口。

目录可发布 `SKILL.md` 和数据资源。服务器端目录运营、用户内容审核和可执行第三方插件按宿主发行方式独立处理。 [Apple 软件要求与第三方软件规则](https://developer.apple.com/app-store/review/guidelines/)

`scripts/smoke-example-ios.sh` 使用临时生成的签名密钥和回环服务。在 iPad 验证宿主内刷新目录、离线读取缓存、安装与显式调用、更新、停用、移除，以及拒绝无效签名、过期目录、旧修订、重定向、越界路径和错误摘要。
