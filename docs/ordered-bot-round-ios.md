# iOS 本机群组顺序发言

`DSHBots.beginOrderedRound(group:text:admin:confirm:)` 调用已打包的 `ds-bot@0.4.7` 原版群组规则。宿主显示按顺序排列的全体成员，让用户确认一次本机群聊。指定组内管理员时由管理员先发言。确认后，运行时保存原始消息、成员顺序和进度，首位成员仍由宿主启动。单成员群组发送及私聊沿用原接口。 [原版路由](official-cli-and-ds-bot-ios.md) · [Swift 接口](../Sources/DSHRuntime/DSHBots.swift)

宿主用 `orderedRound(group:)` 查看恢复状态，显式调用 `advanceOrderedRound(group:roundID:beforeSubmit:)` 推进一步。已有待收集成员时，这一步只读取其 DSH 日志并保存回复。有下一位成员时，宿主先在 `beforeSubmit` 显示成员会话，流式消息和工具审批仍走现有聊天界面，然后由运行时提交。收集回复和推进顺序在同一次持久化写入中完成。下一位成员的提示沿用已有群组可见上下文上限。App 重开后可从持久化状态继续已确认的顺序。

`stopOrderedRound(group:roundID:)` 保存停止状态。即使当前正在切换界面或等待回复，也可立即停止其余成员。已经提交或送达状态不明的成员仍可查看，宿主可以用聊天页原有的取消操作终止它。完成的回复可用 `advanceOrderedRound` 或 `collect(group:)` 收集。已确认空闲且没有完整回复时，`clearPendingTurn(group:)` 可清除该成员并结束此轮。送达状态不明时，运行时用已保存的轮次标识从日志查找原消息，不会重发。若需要重新发出，用户可开始并确认新的一轮。

运行时不自动在前后台继续发出后续成员请求。宿主可以在前台逐步推进，关闭界面后再次查询状态。单个群组同时只有一位进行中的成员。该能力使用当前账号、工作区和宿主已配置的模型服务。

```sh
swift test --filter OrderedGroupRoundTests
node scripts/smoke-bot-routing.mjs
```

专用回归覆盖管理员顺序、确认前零提交、禁止以单人回复插入顺序轮次、上下文交接、回执丢失后的日志恢复、等待中和切换界面中停止、关闭重开及清除未完成请求。已有官方 Engine 本机测试覆盖单人群组工具审批和重启收集。
