# 验证 dsh-ios-runtime 0.2.0

The public tag is a standalone source export of the historical release. The npm installer, Swift runtime, JavaScript engine and dependency locks retain their original versions. The public commit differs from the historical build identifier in RuntimeManifest.json. No precompiled framework is part of this tag.

## 源码与 npm 归档

公开提交从打包时的源码快照独立生成。通用示例移除了特定宿主的消息适配和界面名称，文档移除了内部路径、签名和账号联调记录。原始 npm 归档未被重打包。

| 输入 | 版本或校验值 |
| --- | --- |
| SDK | [dsh-ios-runtime 0.2.0](https://www.npmjs.com/package/dsh-ios-runtime/v/0.2.0) |
| DeepSeek Harness | [0.2.2-rc.5](https://github.com/deepseek-ai/deepseek-harness/tree/9c2670d3bce5275e0d1610272958121af87787bb) |
| NodeMobile | 24.23.0，历史归档含构建机路径。参阅[隔离构建](node-ios.md#隔离构建)。 |
| npm 归档 SHA-256 | `1de592b41a65663a8300a2f96bd232e63d4f2d47da0158f195d218f32693e15f` |

## 从干净目录验证

在 Apple Silicon Mac 上使用 Xcode 和 Node.js 24.23.0。从仓库根目录运行下列命令。需要外部服务、额外引擎或专用测试夹具的用例可能跳过。

```sh
swift test
(cd engine && npm ci --ignore-scripts --no-audit --no-fund && node --test --test-concurrency=2 test/*.test.mjs)
```

核对历史 npm 包时可在单独的临时目录仅下载并校验归档。

```sh
npm pack --ignore-scripts dsh-ios-runtime@0.2.0
shasum -a 256 dsh-ios-runtime-0.2.0.tgz
```

[中文接入](ios-integration.md) · [English quickstart](ios-quickstart-en.md) · [构建验证宿主](../README.md) · [独立验收](runtime-distribution-ios.md)
