# 原生 Git

完整版验证 App 可通过 Swift 宿主调用 libgit2 1.9.7。宿主选定工作区和其中的 Git 项目路径，注册 `DSHNativeGit.hostTool(confirm:)`。模型可以请求 `log`，也可提供两个完整 SHA-1 提交 ID 请求 `mergePreview` 或比较一份文件。普通 DSH 审批通过后，宿主显示操作、仓库路径及选定提交，由用户确认。精简构建继续通过现有 isomorphic-git 工具提供本地 Git 命令。

```swift
let git = DSHNativeGit(workspace: workspace, repositoryPath: "")
let tool = git.hostTool(confirm: confirmGitOperation)
```

`log` 可读取普通对象和由 packfile 存放的提交。每次返回最多 30 条提交摘要。`mergePreview` 执行 libgit2 三方合并，返回冲突路径或干净合并在临时对象库中的树 ID。原工作区的文件、引用和对象库不因预览改变。应用可继续通过既有工具完成已支持的提交、分支和快进合并。

Swift 使用安全工作区读接口创建限量的临时 bare 仓库，载入当前 HEAD、当前分支有效引用和本地对象。快照采用受限的对象文件名和结构，单对象文件最大 64 MiB，合计最大 128 MiB，最多 20,000 个对象文件。运行时不加载原仓库的配置、hooks、alternates、worktree 链接或用户 Git 配置。本地 Git 检查也可打开经确认下载的工作区快照。

## 比较提交中的文件

`host_native_git` 的 `diff` 接受两个完整提交 ID 和一条确切的仓库相对文件路径。模型参数 `ours` 是旧提交，`theirs` 是新提交，`filePath` 是获批文件。宿主再次确认时显示仓库、文件路径和两个提交。libgit2 从普通对象或 packfile 读取两版文件，在独立快照中生成统一补丁。 [libgit2 树差异](https://libgit2.org/docs/reference/v1.9.0/diff/git_diff_tree_to_tree.html) · [Fish Pocket Git 命令参考](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/engine/skills/ios-environment/SKILL.md)

```swift
let preview = try await git.diff(from: oldCommit, to: newCommit,
                                 filePath: "docs/guide.md", confirm: confirmGitOperation)
```

返回 JSON 中的 `diff` 包含 UTF-8 补丁、是否有变更、是否为二进制和存在的旧、新文件模式。支持新增、删除、普通内容修改及可执行位变化。二进制差异只返回 Git 摘要。解压后每版文件最多 512 KiB，文本最多 12,000 个换行，补丁最多 64 KiB。超限会结束比较。补丁只包含获准的文件，源仓库的工作树、索引和引用保持原样。

iPhone 17 Pro Max 模拟器通过原生 Git 的 35 项验收。比较操作覆盖两层审批拒绝、packfile、二进制摘要、添加和删除、无变更、路径越界及输入和输出上限。文本补丁和权限位补丁与桌面 Git 逐字节一致。适配器和审批界面通过 arm64 iPhoneOS 类型检查。

## 构建与来源

```sh
bash scripts/build-libgit2-ios.sh
bash scripts/prepare-example-ios.sh
```

构建脚本固定官方 libgit2 1.9.7 提交 `49e408b3208bc3093757a1c2db938d3590f3f412`，生成 arm64 iPhoneOS 和 arm64 iOS Simulator 静态切片。HTTPS 使用 Apple Secure Transport，并要求 TLS 1.2 或更高版本。构建禁用 SSH 及可选认证库。随包补丁移除裸 Git、明文 HTTP 传输，并要求 HTTPS 请求有当前获准的下载上下文。完整版宿主资源包含官方 COPYING 和相应补丁。分发者按上游许可要求提供相应源码和编译所需改动。 [官方发布](https://github.com/libgit2/libgit2/releases/tag/v1.9.7) · [官方许可证及链接例外](https://github.com/libgit2/libgit2/blob/v1.9.7/COPYING)

libgit2 的内置 llhttp 在构建时使用独立的符号前缀，确保 NodeMobile 与 Git 各自调用所用版本的 HTTP 解析器。llhttp 的 MIT 许可随包提供。

向下列脚本传入 Debug 模拟器 App。默认由脚本创建并清理独立 iPhone 模拟器。若以 `dev.dshruntime.nativegit.fixture.<16 位十六进制>` 为标识构建最小测试 App，可另传已开机模拟器 UUID。脚本使用专用标识测试并卸载该 App。

已在 iPhone 17e（iOS 26.3）使用合成 Git 仓库、实际 packfile 和本机模型夹具验证内嵌 DSH 工具审批、提交日志、三方干净合并树和冲突路径。

```sh
node scripts/smoke-native-git-ios.mjs /absolute/path/to/DSHVerification.app
```

## 合并工作区文件

`DSHNativeGitFileMerge` 使用原生 libgit2 对共同基线、当前版本和另一版本执行三方文本合并。宿主确认页可显示三份文件路径、各自 SHA-256、新文件路径和合并结果预览。审批通过后，适配器重新检查输入字节，在工作区原子创建新文件。目标已有文件或输入在审批期间发生变化时，返回对应错误。检测到冲突时返回冲突状态，由宿主显示给用户。 [libgit2 三方文件合并](https://libgit2.org/docs/reference/v1.9.0/merge/git_merge_file.html)

三份输入必须是 UTF-8 普通文本，每份最多 512 KiB，换行符少于 12,000 个。目标父目录须已存在。宿主可以使用独立的文件合并界面，也可以注册 `host_native_git_file_merge`，让 DSH 先请求普通工具审批，再显示宿主确认页。

```swift
let merge = DSHNativeGitFileMerge(workspace: workspace)
let request = try DSHNativeGitFileMerge.Request(
    basePath: "merge/base.txt", currentPath: "merge/current.txt",
    incomingPath: "merge/incoming.txt", destinationPath: "merge/combined.txt"
)
let receipt = try await merge.merge(request, confirm: confirmFileMerge)
```

独立验证宿主在 iPhone 17e（iOS 26.3）通过 19 项验收。内嵌 DSH 依次运行普通审批拒绝、宿主审批拒绝和成功保存，核对结果 SHA-256。原生验收也覆盖冲突、并发修改、同名文件、输入上限和二进制文本拒绝。适配器与确认界面通过 arm64 iPhoneOS 类型检查。

## 仓库级三方合并

「仓库合并」接受工作区内的 Git 仓库、当前提交和另一提交的 SHA-1、提交作者及说明。预览显示当前分支、两个父提交、共同祖先、结果树和变更路径。确认后，libgit2 在新的独立工作区创建包含两个父提交的合并提交，并检出可用的工作树与索引。「查看合并结果」可从该工作区读取提交记录和文件列表。 [libgit2 提交接口](https://libgit2.org/docs/reference/v1.9.0/commit/git_commit_create.html)

源仓库必须具有完整本地历史、已检出的分支和干净的索引与工作树。当前提交须等于分支快照。两个提交须已分叉且有唯一共同祖先。合并前和发布前均核对源分支、索引、工作树文件及可执行位。冲突、撤销或源状态变化均会结束本次事务。Git 对象导入上限为 24 MiB 和 4,000 项，各提交树和结果树限制为 16 MiB 文件内容及 700 项普通文件和目录。 [libgit2 三方合并接口](https://libgit2.org/docs/reference/v1.9.0/merge/git_merge_commits.html)

「当前仓库的新分支」将审阅后的三方合并提交发布到源仓库的新分支。此模式使用完整的松散对象仓库。原分支仍指向当前提交时，可用现有 `git merge --ff-only <合并分支>` 将其推进到两父合并提交。包含 packfile 的源仓库可使用「独立工作区」。

Swift 发布流程和 Node 工作区 Git 在 `.git` 目录共用操作标记。发布前再次核对分支、索引、工作树和源对象，随后写入内容寻址的新增对象，再以不覆盖的原子写入创建目标分支引用。冲突、拒绝、活动标记或审阅后的源对象变化会中止发布。退出进程的标记在下一次查验时失效。若进程在写入对象后、创建引用前退出，可能留下未引用的 Git 对象。直接修改索引和工作树仍由现有快进流程负责。

```swift
let merger = DSHNativeGitRepositoryMerge(workspace: workspace, repositoryPath: "project")
let request = try DSHNativeGitRepositoryMerge.Request(
    ours: currentCommitID, theirs: incomingCommitID, authorName: authorName,
    authorEmail: authorEmail, message: "Merge reviewed commits"
)
if let receipt = try await merger.merge(request, confirm: confirmRepositoryMerge) {
    let mergedWorkspace = try receipt.openWorkspace()
    let history = try await DSHNativeGit(workspace: mergedWorkspace).log(confirm: confirmLocalRead)
}
```

```swift
let receipt = try await merger.merge(request, destination: .repositoryBranch, confirm: confirmRepositoryMerge)
```

iPhone 17e（iOS 26.3）最小宿主通过 31 项原生 Git 验收，其中 12 项覆盖仓库级合并。桌面 Git 读取 iOS 生成的仓库后核对了两个父提交的顺序、结果树、分支、可执行文件索引和干净工作树。模拟器也验证了冲突、拒绝、已暂存和未跟踪文件、审批期间分支或工作树变化，以及结果工作区同名时保留已有目录。适配器及界面通过 arm64 iPhoneOS 类型检查。

iPhone 17 Pro Max（iOS 26.3）独立宿主通过 45 项 Git 验收。实测审批拒绝、合并冲突、分支占用、审批期间 Git 对象变化，以及 Swift 和内嵌 Node 对运行中进程标记的处理。桌面 Git 核对原仓库发布时的 HEAD 和索引字节、合并提交的父提交与树。模拟器内的 Node 工作区 Git 随后将 `main` 快进到同一合并提交，并通过桌面 Git 的干净工作树和可执行文件索引校验。arm64 iPhoneOS 类型检查已通过，签名真机运行待验。

## 读取远程仓库

在完整版宿主的工具菜单打开「远程 Git」。输入 HTTPS 仓库地址和分支，可启用「检出文件」。确认框显示完整地址、分支和所选操作。libgit2 读取指定分支最新提交，将 Git 元数据保存在当前工作区的 `git-imports/<UUID>/.git`。启用检出后，普通文件位于同目录，可通过工作区文件接口打开。点击提交历史可以查看已保存的快照。

每次读取生成深度为 1 的独立快照，已有快照可继续打开。HTTPS 采用系统证书信任和主机名校验。传输最多接收 24 MiB，操作检查 25 秒的期限，连接或单次等待设为 8 秒。

启用检出时，libgit2 在私有临时目录创建标准工作树和 Git 索引。检出最多写入 16 MiB 文件内容，树条目最多 700 个，相对路径最长 512 字节。工作树和 Git 元数据合计最多 32 MiB。检出保留原始 Git 文件字节，停用过滤器，并拒绝包含符号链接、子模块或其他不支持类型的树。整份快照通过检查后才原子发布。 [libgit2 工作树检出](https://libgit2.org/docs/reference/v1.9.0/checkout/git_checkout_tree.html)

```swift
let reader = DSHRemoteGit(workspace: workspace)
let request = try DSHRemoteGit.Request(repository: "https://example.com/team/project.git", branch: "main", checkout: true)
if let receipt = try await reader.fetch(request, confirm: confirmRemoteRead) {
    let git = DSHNativeGit(workspace: workspace, repositoryPath: receipt.repositoryPath)
    let history = try await git.log(confirm: confirmLocalRead)
    // The host displays the approved local history.
}
```

### 私有 HTTPS 仓库

在「远程 Git」启用「使用凭据」，从「管理此来源」保存 Git 用户名与具有仓库读取权限的访问令牌。每次读取的确认框显示仓库 URL、分支和是否使用已选凭据。验证 App 为各工作区隔离凭据，宿主 SDK 也可用稳定的账号标识指定 Keychain 范围。记录使用本机解锁时可读的 Keychain 保护级别。 [Apple Keychain 保护级别](https://developer.apple.com/documentation/security/ksecattraccessiblewhenunlockedthisdeviceonly)

运行时仅对通过证书校验的获批 HTTPS URL 响应 HTTP Basic 质询，授权范围包含主机、有效端口和确切仓库路径。读取时原生传输只允许 `git-upload-pack` 的广告查询和读取请求，拒绝重定向和代理。确认期间凭据替换或移除会取消本次读取。原生传输的诊断日志采用 URL 和状态信息，凭据保存在 Keychain。 [HTTP Basic 与 TLS](https://www.rfc-editor.org/rfc/rfc7617.html) · [libgit2 凭据接口](https://libgit2.org/docs/reference/v1.9.0/credential/git_credential_userpass_plaintext_new.html)

```swift
let vault = try DSHRemoteGitCredentialVault(hostBundleID: bundleID, accountScope: accountID)
let repository = try DSHRemoteGit.Request(repository: httpsRepositoryURL, branch: "main")
if let selected = try vault.selection(for: repository) {
    let approved = try DSHRemoteGit.Request(repository: repository.url.absoluteString, branch: repository.branch,
                                            checkout: true, credential: selected)
    let reader = DSHRemoteGit(workspace: workspace, credentials: vault)
    let receipt = try await reader.fetch(approved, confirm: confirmRemoteRead)
}
```

### 快进推送

在验证 App 的「远程 Git」中打开「推送分支」。填写本机仓库、推送提交、目标分支及远端当前提交。目标复用为同一 HTTPS 来源保存的 Keychain 凭据。审阅页显示这次写入使用的分支、两个 SHA 及完整 URL。确认成功后可复制实际推送的提交 ID。

`DSHRemoteGitPush` 将一条本机分支上已提交的确切 SHA 推送到已有的 HTTPS 目标分支。宿主确认页可显示本机仓库及分支、目标 URL 和分支、预期远端旧 SHA、新 SHA 和已选凭据。确认后，运行时检查本机分支和凭据版本，在限量临时对象库中验证新提交是旧提交的后代。原生协商回调在发送 pack 前核对唯一一条目标 ref 更新的旧 SHA 和新 SHA。服务器仍使用同一个旧 SHA 校验写入时的分支状态。 [libgit2 上传接口](https://libgit2.org/docs/reference/v1.9.0/remote/git_remote_upload.html) · [Git 提交流程](https://git-scm.com/docs/gitprotocol-pack#_reference_update_request_and_packfile_transfer)

推送使用选定来源的 Keychain 凭据，限于 `git-receive-pack` 的合法广告与 pack 上传。目标须为已有分支，源仓库须具有完整历史。每次上传最多 24 MiB，限 8,000 个 pack 对象。结果需要服务器确认该分支已更新。已开始发送但无法取得确认时，SDK 报告结果待核对。宿主可先读取目标分支的最新状态，再决定是否重新审阅。

```swift
let destination = try DSHRemoteGit.Request(repository: httpsRepositoryURL, branch: targetBranch,
                                           credential: selectedCredential)
let request = try DSHRemoteGitPush.Request(repositoryPath: "project", destination: destination,
                                           expectedRemoteCommit: remoteCommitID, localCommit: localCommitID)
let push = DSHRemoteGitPush(workspace: workspace, credentials: vault)
let receipt = try await push.push(request, confirm: confirmPush)
```

开启 `DSH_NATIVE_GIT` 且有模拟器 Keychain entitlement 的 Debug App 可以运行下列验收。脚本使用本机临时 CA 和标准 Git 的合成读写仓库，并创建和清理独立的 iPhone 模拟器。 [Apple entitlement 排查](https://developer.apple.com/documentation/security/errsecmissingentitlement) · [libgit2 拉取接口](https://libgit2.org/docs/reference/v1.9.0/remote/git_remote_fetch.html) · [TLS 库](https://developer.apple.com/documentation/security/secure-transport)

```sh
node scripts/smoke-remote-git-ios.mjs /absolute/path/to/Debug.app
```

带模拟器 Keychain entitlement 的独立宿主在 iPhone 17 Pro Max（iOS 26.3）通过 26 项 HTTPS 验收。真实 Keychain 保存、确认和移除、私有仓库工作树检出、错误凭据、来源端口和账号隔离、确认期间替换以及携带凭据后的跳转拦截均通过。夹具记录认证的 pack 下载一次，异来源收到的 HTTP 和凭据均为零。C 静态库通过双架构构建，Swift 适配器及界面通过 arm64 iPhoneOS 类型检查。此前完整版通过匿名工作树验收。

增加推送后，同款模拟器的标准 Git 读写夹具通过全部 37 项验收。实际提交的三个 `receive-pack` 请求覆盖确认成功、远端在广告后变更而拒绝更新，以及服务端已写入但丢失回执。服务端核对了每个 pack 的旧 SHA、新 SHA 和分支名，最终只存在预期分支，并保留了本机索引与工作树。新增适配器通过双架构原生构建，推送界面通过 arm64 iPhoneOS Swift 类型检查。
