# 在 iOS 和 iPadOS 上复核 0.3.x

从[隔离构建](node-ios.md#隔离构建)得到本地归档。准备两个已启动的 Apple Silicon 模拟器，将它们的标识符分别放入 `IPHONE_SIM` 和 `IPAD_SIM`。下列命令只安装一次性验证 App，无需登录或提供模型密钥。

```sh
archive="${DSH_IOS_TARBALL:-$PWD/.artifacts/path-review.tgz}"
for sim in "$IPHONE_SIM" "$IPAD_SIM"; do
  bash scripts/smoke-example-distribution-ios.sh --runtime "$sim" "$archive"
done
```

每次测试都从空目录安装，使用 npm 锁再次安装，校验 `SHA256SUMS` 后编译独立 Swift App。随包 Worker 缺失时测试应失败。

| 阶段 | 验收条件 |
| --- | --- |
| `create` | 初始化 ACP，流式回复可见。批准、拒绝各一次，等待授权时可取消。 |
| `resume` | 终止 App 再启动，恢复原会话 ID，继续对话。 |
| `features` | 核对嵌入版本、能力状态和已读切换，使用同一会话。 |
| `bundled-mcp` | 未授权时拒绝，批准后返回预期结果。撤销时关闭正在等待批准的流，拒绝迟到的批准，重开原会话并重新授权 5 轮。 |

## 其他验证入口

- [原生框架与签名](node-ios.md#从归档复核)涵盖设备链接、模拟器 App 签名、OpenSSL 内置功能和 SQLite。
- [SwiftUI 快速接入](ios-quickstart-zh.md)使用回环服务，首次和重启后都应看到 `end_turn`。
- [会话导入](deepseek-history-import.md)可用 `--history` 替代上面的 `--runtime`，测试本地格式、拒绝损坏输入和续聊。云端历史需要另行授权。
- [MCP](bundled-mcp-stdio-ios.md)、[排程](schedule.md)、[PTC](quickjs-ios.md)、[文件](workspace-files-ios.md)和[网页](browser-tools.md)有独立用例。
- 模拟器结果只适用于所测 SDK、系统和合成输入。[能力表](dsh-0.3-ios-capabilities.md#待真实环境验收)单列签名真机、系统权限和外部服务。
