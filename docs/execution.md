# iOS 工作区和官方 DSH 工具

运行时加载 npm 发布的 `@deepseek-ai/dsh-tool-fs`、`@deepseek-ai/dsh-terminal` 和 `@deepseek-ai/dsh-tool-bash-persistent`。版本随官方 DSH 核心锁定。工具名、输入参数、会话事件及回执由官方包定义。工作区文件系统和终端后端由宿主提供。

## 工作区

- 宿主为会话提供独立的绝对工作区。`read`、`write`、`edit`、`apply_patch` 和 `bash` 使用同一份工作区数据。文件调用使用 DSH 的 UTF-8、版本与原子替换语义。
- 命令中使用相对路径或 `/workspace`。文件工具也识别 `/workspace`。每个智能体持有独立的 Bash 当前目录和变量。终端单元随对应智能体的生命周期释放。
- 运行时通过官方 DSH 审批通知宿主。宿主拒绝、撤销或取消流程后，模型得不到该次未经批准的工具内容。审批权限受到此 App 提供的项目目录限制；选择其他目录需要宿主创建相应的工作区。
- 最初的 `read_workspace_text` 和 `terminal/run` RPC 供已经接入的应用继续使用。`terminal/run` 的文本命令在选定文件副本上执行，Git 命令与官方 `bash` 共用实际工作区。

## Bash 兼容性

宿主可通过 `DSHClient.executionCapabilities()` 查询嵌入式 Node 版本、当前 shell 和终端提供的命令，以及工作区工具。命令列表说明可调用的入口。每个命令的参数与工作区限制仍在执行时生效。`read_image` 使用同一套工具审批，要求当前模型声明图片输入，支持源文件不超过 2 MiB、最长边不超过 2048 像素的 PNG 或 JPEG。PNG 须为非交错静态图。归档引擎会保留规范化后的图片引用供会话恢复。

官方 `bash` 工具通过自己的终端后端接口驱动 `just-bash`。在嵌入式 Node 线程内执行脚本可以使用常见 Bash 语法、变量、管道、重定向及 `cat`、`find`、`grep`、`rg`、`sed`、`awk`、`jq` 等文本命令。支持普通文件及目录，调用受输出、执行时间和工作量限制。终端的输入、保留输出和取消均在进程内处理。

当前后端没有 OS 进程组、外部可执行文件或终端设备。SSH、系统终端程序、网络命令及系统级进程管理需要其他宿主能力。App 处于后台时何时能执行由 iOS 决定。

`node --list` 列出随 App 发布的 Node 程序。宿主终端和经审批的 Bash 可用相同程序处理 UTF-8 输入，并独立取消 Worker。 [程序与打包](node-programs.md)

## 本机 Git

`isomorphic-git@1.45.10`（MIT）在内嵌 Node 内执行。宿主终端可传入 `command: "git"` 和文字参数，模型使用官方 Bash 路径并经过现有审批。支持以下命令，提交标识使用 `DSH Workspace <dsh-workspace@local.invalid>`。

```sh
git --version
git init
git add -- notes.txt
git status --short
git commit -m "Record workspace changes"
git log -n 5
git branch
git branch review/notes
git switch review/notes
git switch -c review/next
git switch main
git merge --ff-only review/notes
```

支持工作区内的普通文件、可执行文件和松散 Git 对象。切换已有分支或快进合并前，工作区和索引必须干净，未跟踪及忽略的文件都要移出。运行时先检查路径、对象和活动中的 Git 操作，再更新工作区与索引，最后更新分支，或在操作失败时尝试回滚。

合并只支持直接快进。目标已包含在当前分支时返回无变化，双方分叉时明确报错，保留文件、索引和分支。三方合并、冲突标记、文件与目录互换、packfile、子模块和远程 Git 操作仍待支持。 [文件系统接口](https://isomorphic-git.org/docs/en/fs) · [Git 签出接口](https://isomorphic-git.org/docs/en/checkout)

## 验证

Windows 的官方本地文件系统在覆盖文件时用 Koffi 保留目标 DACL。安装桌面依赖时保留平台的可选依赖；iOS 构建脚本会省略桌面二进制。

```sh
cd engine
npm ci --include=optional --ignore-scripts --no-bin-links --no-fund --no-audit
node --test test/workspace-fs.test.mjs test/workspace-git.test.mjs test/runtime.test.mjs
```

测试覆盖官方文件工具的读、写、编辑和补丁，真实工作区的 shell 输出文件，审批处理，当前目录和变量跨调用保留，以及对工作区外路径、符号链接和硬链接的约束。Git 测试在同一仓库中交叉使用宿主终端和官方 Bash，检查审批前和拒绝后不执行快进，以及批准后的分支、文件和索引。额外测试检查分叉、未提交改动、已忽略文件、活动合并状态及更新失败后的回滚。用 `test/acp.test.mjs` 可复核官方 ACP 客户端协议。签名真机使用对应的设备切片单独验收。
