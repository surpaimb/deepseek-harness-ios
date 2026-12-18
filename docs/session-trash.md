# 会话回收站

宿主可以通过 `DSHClient` 将已关闭的本机根会话移入回收站、查看当前账号与工作区的回收站，以及恢复原会话。回收站操作通过已认证的本机 RPC 交给宿主界面。宿主在用户确认选中的会话后调用写入接口，再刷新会话列表。

通用验证 App 的 **会话回收站** 使用 `sessionTrashCandidates()` 列出当前账号和工作区已关闭的根会话。移入前会显示会话标识并要求确认。恢复后的会话重新出现在可打开的列表中，保留原记录和 ID。当前打开的会话会在关闭后进入可管理范围。

```swift
try await client.moveSessionToTrash(sessionID: selectedSessionID)
let recoverable = try await client.trashedSessions()
if let item = recoverable.first(where: { $0.sessionId == selectedSessionID }) {
    try await client.restoreTrashedSession(sessionID: item.sessionId)
    try await client.resume(sessionID: item.sessionId)
}
```

移动和恢复通过同一私有存储卷内的原子重命名发布。重复调用会返回 `false`。原会话 ID、日志和附件引用随会话保留。回收站记录在当前账号的运行时目录中，工作区按创建时保存的范围校验。旧记录使用其原始创建目录。宿主重开账号或运行时后可以重新读取同一回收站。

运行时会拒绝移动仍有所有者的会话、拥有运行中子会话的根会话，或仍被调度任务用作目标的会话。通常先结束当前操作，并在 ACP 连接中对目标会话执行 `session/close`。官方 SDK 的本机 RPC 模式在整个账号运行期间持有会话，宿主可在会话工作结束后调用 `closeScope()`，重新打开同一账号和工作区，在恢复该会话前执行删除到回收站。目标存在调度任务时，可以在宿主调度管理界面更新其目标，或删除相应任务。

回收站内没有已保存的子智能体会话和调度引用的根会话，可以经用户确认后永久删除，包括带图会话。运行时以账号为范围，核对活动会话和回收站内的引用，只移除本次删除后无人引用的私有图片副本。共享图片仍可在对应会话中打开，原始工作区文件保留。 [上游会话回收站](https://github.com/xrn1997/dsh-session-delete#数据存储与安全)

会话日志先原子换成删除标记，防止旧链接或归档重新创建相同 ID。图片清理需要等账号的其他会话写入退出。若正在写入、对象异常或 App 中断，标记会保留待检查的图片 ID。重新打开原账号与工作区会再检查引用，完成后只保留会话身份标记。宿主可读取 `purgeTrashedSession` 返回的 `attachmentCleanupPending` 并向用户显示清理状态。

通用验证 App 可从回收站单条会话的更多操作菜单选择「永久删除」。系统弹窗显示该条会话的完整 ID、记录数、专用图片副本和无法恢复的说明，并提供取消。Swift API 会提交确认时的记录数。若确认后会话被恢复并追加记录，运行时要求刷新并重新确认。

```swift
let result = try await client.purgeTrashedSession(selectedItem) { item in
    try await confirmPermanentDeletion(item)
}
```

## 复现

```sh
node --test engine/test/session-trash.test.mjs engine/test/images.test.mjs
bash scripts/smoke-example-ios.sh <booted-simulator-UDID>
```
