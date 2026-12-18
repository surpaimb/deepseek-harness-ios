# iOS Node 程序与 pnpm 离线打包

共享运行时在嵌入式 Node 24.23.0 的独立 Worker 中运行随 App 发布的 Node 程序。宿主通过 `runtime/execution-capabilities` 或 Swift 的 `executionCapabilities()` 查询实际随包发货的程序。Bash 在已有审批之后进入同一个 Worker 适配。

```sh
node --version
node --list
printf '%s\n' 'title: 本机工作区' | node yaml-to-json
cat notes.txt | node text-summary
```

`yaml-to-json` 将单个 YAML 文档转为 JSON，使用锁定的 MIT 许可解析器。 `text-summary` 从 UTF-8 输入返回字节数、行数和 SHA-256。宿主终端 `terminal/run` 的 `workspaceFiles` 可选择文本快照，执行时将文件名作为第二个参数。

```json
{
  "runId": "node-note-summary",
  "command": "node",
  "args": ["text-summary", "notes.txt"],
  "workspaceFiles": ["notes.txt"],
  "timeoutMs": 3000
}
```

应用维护者在构建前把可信 ESM 加到 `engine/execution/node-programs/`，并在 `index.mjs` 显式登记。默认导出函数接收 `{ args, stdin, files }` 并返回退出码，通过标准输出和标准错误写回结果。程序收到选定文本快照和空环境，输入共 64 KiB，输出每流保留至多 64 KiB，单次运行最长 5 秒，也可用终端取消接口提前终止。Worker 负责独立执行、超时和取消。程序受宿主信任，并可调用随 Node 提供的 API。命令的程序入口限于构建时注册表。 [Node Worker](https://nodejs.org/api/worker_threads.html) · [Node 权限模型](https://nodejs.org/api/permissions.html)

## pnpm 构建路径

用 Node 24.23.0 和锁定的 pnpm 11.28.5。可在当前项目的 `.artifacts` 下安装 CLI，也可用已经安装的同版本 CLI。 `pnpm-lock.yaml` 从既有 npm 锁导入并提交。依赖变更时同步维护两份锁。

```sh
npm install --prefix "$PWD/.artifacts/pnpm-cli" --save-exact --ignore-scripts pnpm@11.28.5
export DSH_PNPM_EXECUTABLE="$PWD/.artifacts/pnpm-cli/node_modules/.bin/pnpm"

# Build-machine download, using the committed lock and with lifecycle scripts disabled.
bash scripts/stage-ios-engine.sh --prime-pnpm-store "$PWD/.artifacts/pnpm-ios-store"

# Offline packaging, including in prepare-example-ios.sh.
export DSH_ENGINE_PNPM_STORE="$PWD/.artifacts/pnpm-ios-store"
bash scripts/prepare-example-ios.sh
```

指定 store 后，打包执行 frozen lock 和 offline 安装。缺少 tarball 时直接失败。随包的 Official Headless 从引擎的模块目录取用 DeepSeek 依赖，暂存阶段验证入口可导入。打包检查软链接保留在引擎包内，省略可选桌面依赖并拒绝桌面原生 addon。现有 npm 路径沿用 `package-lock.json`。`pnpm` 在构建机管理 App 依赖，手机不运行包管理器。 [pnpm 锁导入](https://pnpm.io/cli/import) · [pnpm 离线安装](https://pnpm.io/cli/install)
