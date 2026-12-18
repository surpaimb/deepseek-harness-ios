# 图片与会话回收站参考插件

Fish Pocket 的固定参考版本把 `dsh-image-gen@0.11.4` 用于生图后端，把 `@xrn1997/dsh-session-delete@0.14.1` 用于会话删除后端。两者都随附 Apache-2.0 许可证，后者额外随附包含 MIT 来源和内嵌依赖的 `THIRD_PARTY_NOTICES.md`。本次对照的是各开发者的原始 npm 发布包。 [参考版本声明](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/THIRD_PARTY_NOTICES.md#L185-L189) · [图片插件发布](https://www.npmjs.com/package/dsh-image-gen/v/0.11.4) · [回收站插件发布](https://www.npmjs.com/package/@xrn1997/dsh-session-delete/v/0.14.1)

| 原始发布 | 实际入口及依赖 | 通用 iOS 实现 |
| --- | --- | --- |
| `dsh-image-gen@0.11.4`，npm `gitHead` `0841c78d94512ff9364ccef963aa1da026d7d928` | `lib/index.js` 的 `apply` 依赖 Cordis 的 `tools`、`attachments`、`credentials`。图片、工作区保存、Studio 和画布各有 Node HTTP 路由。后端按 `DSH_HOME` 解析图片库与附件。`./client` 单独提供 React UI。 | 原生生成、编辑、导入和图库通过既有 Swift 接口，按工作区与用户确认处理图片和凭据。原始 npm 插件仅用于本地合约测试。 [生图](native-image-generation.md) · [编辑](native-image-editing.md) · [图库](image-gallery-ios.md) |
| `@xrn1997/dsh-session-delete@0.14.1`，npm `gitHead` `8c00fa6f97c483929f5fff870f290170642f1c6a` | `lib/index.js` 的 `apply` 依赖 `workspaceRegistry`、`storageDomain`、`connection.fetch`。它使用桌面 DSH 的 JSONL/Zstd 存储格式及桌面工作区映射。`./client` 提供回收站和删除界面。 | 预审原始 npm 插件用 Cordis 挂载，只读列表使用当前工作区回收站的实际移动端会话。移入、恢复和经确认的永久删除通过原生 Swift 接口。 [预审插件](reviewed-plugins-ios.md) · [会话回收站](session-trash.md) |

## 复验

```sh
npm ci --prefix engine
node scripts/check-reference-plugin-contracts.mjs
node --test engine/test/session-trash.test.mjs
```

合约检查从 npm 获取这两个固定发布，校验 SHA-512，再加载对应的真实 JS 入口。设置 `DSH_REFERENCE_PLUGINS_OFFLINE=1` 可用缓存复验。图片检查校验合成附件的元数据。回收站检查在进程内模拟宿主，注册原始 Fetch 路由并请求其只读 `ping`，检查清理卸载。测试使用隔离的临时路径，服务请求和会话写入均为零。通用 App 的 Debug 设备运行时测试独立使用合成会话验证本机列表、移入回收站、恢复及继续会话。
