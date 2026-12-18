# iOS 工作区 Python

选中的 `.py` 文件在 iPhone 或 iPad 本机执行。构建时随 App 提供 Pyodide `314.0.8`，其中包含编译为 WebAssembly 的 CPython `3.14.2` 和标准库。工作区源码运行在 WebKit 内容进程内，使用 WebAssembly 的虚拟文件系统。随包任务和离线 pip 使用宿主应用进程内的原生 CPython，完整 App 默认采用 Python.org `3.15.2`。 [Pyodide 版本](https://github.com/pyodide/pyodide/tree/314.0.8) · [原生 CPython](cpython-ios-proof.md)

## 用户操作和宿主 API

`DSHWorkspacePythonSheet` 提供 Files 导入、完整源码预览、标准输入、运行和停止。导入会把经过 UTF-8 和大小验证的源文件复制到当前工作区的 `python-scripts/<UUID>.py`。每次导入分配新路径。选择「用于 DSH」时，宿主收到当前源码快照并可把它绑定到该会话。 [SwiftUI 接入](../Optional/CPython/DSHWorkspacePythonSheet.swift)

```swift
let selected = try await DSHWorkspacePython.select("analysis.py", in: workspace)
let result = try await selected.run(stdin: "12,34\n", arguments: ["--format=csv"])
```

把两个 `Optional/CPython/DSHWorkspacePython*.swift` 文件加入 iOS 17 或更高版本宿主目标，并将暂存的 `WorkspacePython` 目录按原名作为文件夹资源复制。绑定 DSH 时，在宿主用户动作中记录 `DSHWorkspacePython.importFile(from:into:)` 或工作表返回的快照，然后注册如下工具。宿主必须使用自己的工具审批和事件派发，并在工作区切换时清空已选脚本。

```swift
let pythonTool = DSHWorkspacePython.selectedScriptTool {
    await scope.currentImportedPythonScript()
}
```

`host_workspace_python_script` 接收选中快照的 `path` 和 `stdin`。审批通过后重新读取宿主的当前选择，要求路径完全一致。脚本路径由 Files 导入分配，旧审批无法运行替换后的快照。`selected.tool()` 也可用于注册一个固定绑定的脚本。 [Swift API](../Optional/CPython/DSHWorkspacePython.swift)

## 使用已安装的离线 Python 包

宿主启用离线 pip 后，用户可在当前工作区独立安装随包的 `idna==3.11` 和 `wcwidth==0.2.14`，也可通过 Files 选择本地的纯 Python wheel。界面会显示包名、版本、声明的许可证和本次快照的 SHA-256。确认后原生 pip 安装同一份快照。 [离线 pip](cpython-ios-proof.md#在-ios-内离线安装)

```swift
let wheel = try await packages.reviewWheel(from: selectedFileURL, in: workspace)
// Show wheel.name, wheel.version, wheel.license and wheel.sha256 to the user.
// Call install after confirmation.
let catalog = try await packages.install(wheel)
```

普通运行和经 DSH 批准的运行都可导入当前已安装的包。每次运行先核对当前账号、工作区及每个已安装文件，再将原版 wheel 临时放入 WebAssembly 文件系统。Python 使用 `zipimport` 读取，虚拟文件系统随后保持只读。移除一个包后，新运行仍可导入其余安装的包。宿主可在两个入口传入同一个依赖提供器。

```swift
let wheels: DSHWorkspacePython.InstalledWheelProvider = { try await packages.workspaceWheels() }
let result = try await selected.run(stdin: "例子.测试", installedWheels: wheels)
let tool = DSHWorkspacePython.selectedScriptTool(installedWheels: wheels) {
    await scope.currentImportedPythonScript()
}
```

## 执行边界

每次调用新建非持久 WebKit 页面和一个 Web Worker，运行结束、取消或超时时销毁。Web Worker 接收源码、标准输入、显式参数、随包运行资源和本次获准的 wheel 字节。WebAssembly 虚拟文件系统与宿主工作区、App 容器和钥匙串分开，默认限制虚拟文件写入。页面的内容安全策略和 WebKit URL 规则只允许本机 Blob 资源。运行时 `fetch` 仅回应随包解释器和标准库两种资源。 [WebKit 内容规则](https://developer.apple.com/documentation/webkit/wkcontentrulelist) · [Pyodide 执行方式](https://pyodide.org/en/314.0.8/usage/wasm-constraints.html)

源码上限 64 KiB，标准输入 32 KiB，标准输出和标准错误各 8 KiB。依赖入口接收已通过安装校验的 wheel，最多 8 个，每个最多 128 KiB，合计最多 512 KiB。WebAssembly 线性内存上限 128 MiB。每个宿主进程同一时间运行一次，默认脚本时限 12 秒。 [CPython iOS 嵌入文档](https://docs.python.org/3.14/using/ios.html)

此功能处理用户选择的源码并返回结果，不用于下载、安装或改变宿主 App 功能。分发宿主时需要说明脚本入口及执行边界。 [App Store 审核规则 2.5.2](https://developer.apple.com/app-store/review/guidelines/#software-requirements)

## 构建和验收

```bash
scripts/stage-workspace-python-ios.sh /path/to/WorkspacePython
scripts/smoke-workspace-python-ios.sh <simulator-UDID>
scripts/smoke-workspace-python-ios.sh --device-build
```

可在已启动的模拟器上复用完整 App 的 Python 资源和现成 DSHRuntime 对象，独立验证离线包接力。验证中的 DSH 引擎通过 Mac 回环地址提供，原生 pip 和 WebKit 执行都在模拟器内进行。

```bash
scripts/smoke-workspace-python-packages-ios.sh <booted-simulator-UDID> \
  <verification-simulator.app> <DSHRuntime-simulator-products> \
  <directory-containing-Python.framework-headers> <staged-Engine-main.mjs>
```

可设置 `DSH_WORKSPACE_PYTHON_OFFLINE_PIP_STAGE`，让测试在已有 App 的 CPython Framework 上使用重新暂存的锁文件、wheel 和许可证。

iPad Pro（iPadOS 26.3.1）用原生离线 pip `26.2.2` 分别安装并移除两个包。工作区脚本成功编码中文域名 `例子.测试`，并用 `wcwidth` 算出 `中文` 占 4 列。测试通过了安装前和移除后的不可导入、wheel 只读、账号与工作区隔离、拒绝被额外文件修改的安装，以及 DSH 调用的拒绝与批准。

iPad 端到端测试使用原生 CPython 3.15.2 和 pip 26.2.2。报告核对了审核后替换原文件、安装所审阅的快照、隔离工作区导入、拒绝版本替换及缺失依赖、作用域隔离、损坏归档拒绝导入、移除和 DSH 逐次审批。独立原生测试另核对相同摘要的重复安装及受损包的删除。

暂存只复制锁定的 npm 发布文件及随包许可证，校验 Pyodide 归档的 SHA-256 `9a52704e0ae5b07aaacb8e4fed9f1658e8024694a078695ea45ac79dee4cefcb`。项目脚本将 WebAssembly 内存上限设为 128 MiB，并从包清单移除远程包索引。首次暂存可填充本机缓存。设置 `DSH_WORKSPACE_PYTHON_OFFLINE=1` 可要求完全离线，`DSH_WORKSPACE_PYTHON_CACHE` 可覆盖默认 `.artifacts/python-workspace-pyodide`。发行包含 Pyodide MPL-2.0、CPython PSF-2.0 和 Emscripten MIT/NCSA 声明、固定上游源及构建说明。 [Pyodide 发布](https://www.npmjs.com/package/pyodide/v/314.0.8) · [源代码说明](../Optional/CPython/Source-notices.txt)

iPhone Air 模拟器（iOS 26.3）验证了实际 CPython `3.14.2`、标准库 csv 和 Decimal、UTF-8 输入输出、用户文件导入及拒绝不合格源码、不可变脚本选择、宿主文件及 JavaScript 能力隔离、128 MiB 内存限制、错误输出、超时、取消和后续执行。SwiftUI 文件选择界面已构建，模拟器验收从导入接口注入本地文件 URL。arm64 iPhoneOS 示例包含 SwiftUI 界面和运行时资源，已通过无签名构建。签名真机待验收。
