# iOS 签名 JavaScript 插件目录

完整验证 App 的「本机工具 → 本机 JavaScript 插件 → 在线目录」可按宿主配置的目录地址、发布者 Ed25519 公钥和通用链接域读取目录。首次拉取由用户发起。返回目录时可使用仍在有效期内的上次验签清单。

选定版本后只下载该归档。运行时核对签名清单中的长度、SHA-256、插件 ID、版本和用途，再展示源代码。确认安装时会重新检查目录版本、有效期、发布者和当前年龄。升级后的插件默认停用。启用后，每次 DSH 调用仍要展示输入并经用户批准。QuickJS 脚本仅接收标准输入和返回受限输出。 [插件执行边界](quickjs-ios.md)

安装记录保留发布者归属。另一个发布者或本地脚本不能用同一 ID 替换已安装版本。读取受年龄限制的已安装源码、启用及运行同样检查宿主提供的年龄。降低年龄后，已注册的工具也会重新核对执行权限。

## 清单与发布

目录 HTTPS 地址返回一个 JSON 信封，其中 `payload` 是清单 UTF-8 字节的 Base64 编码，`signature` 是对同一字节序列签出的 Ed25519 签名的 Base64 编码。宿主配置 32 字节公钥的 Base64 编码。发布者私钥由签名流程保管。

清单包含 `kind`、`formatVersion`、`revision`、`expiresAt` 和 `entries`。`kind` 为 `dsh-quickjs-plugin-catalog`，`formatVersion` 为 `1`，`revision` 为递增整数，`expiresAt` 为 UTC Unix 秒。每条记录包含以下字段。

| 字段 | 要求 |
| --- | --- |
| `id`、`version`、`description` | 与归档中的插件元数据一致。版本为三段数字。 |
| `archive` | 相对目录 URL 的同源 `.json` 路径。 |
| `sha256`、`bytes` | 归档原始字节的小写 SHA-256 与长度。 |
| `minimumAge` | `0` 表示全年龄。受限记录使用 `1` 至 `18`。 |
| `universalLink` | 宿主信任的 HTTPS 域下的 `/plugins/<id>`。 |

目录最多 200 条记录，信封最多 256 KiB，单个归档最多 400 KiB。下载不携带凭据，并拒绝重定向。修改已签名的清单须发布新的目录版本，替换脚本内容须提高插件版本。插件执行范围见 [本机 JavaScript](quickjs-ios.md)。

发布者可在本机生成信封。计划文件包含 `revision`、`expiresAt`、`universalLinkOrigin` 和 `entries`，每条计划记录填写 `archive` 和 `minimumAge`。归档路径相对于要发布的目录文件所在目录。签名工具从包中读取插件元数据，并计算原始归档的长度与摘要。已有目录文件受到覆盖保护。

```sh
node scripts/sign-quickjs-plugin-catalog.mjs release-plan.json /private/path/publisher-ed25519.pem public/catalog.json
```

验证 App 的目录由配置启用。本轮验收使用仅在 Debug 模拟器中允许的本机回环发布者。面向公众发行仍须由部署方配置发布域与通用链接，以及符合实际分发形态的年龄来源和治理流程。 [Apple 审核规则 4.7](https://developer.apple.com/app-store/review/guidelines/#third-party-software)

## 复测

```sh
bash scripts/smoke-verification-local-js-ios.sh --catalog <simulator-UDID>
```

同一脚本省略 `--catalog` 可运行从本机编辑器创建插件的回归。目录脚本以临时签名公钥启动测试发布者和本机模型，验收证据保存到 `.artifacts/verification-quickjs-catalog-ui/`。

iPhone 17 Pro Max 和 iPad Pro 11 英寸模拟器均通过真实 App 界面测试。初始年龄未知时受限版本不可下载。测试拒绝损坏的归档，随后验证首版与升级版源码、审批及不同的脚本输出，拒绝回退目录，并在重置年龄后从同一 DSH 会话撤回工具。测试完成后移除插件。
