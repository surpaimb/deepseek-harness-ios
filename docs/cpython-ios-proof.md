# iOS 内嵌 CPython 验证

CPython 适配在 iOS 宿主进程内链接 `Python.framework`。完整验证 App 默认使用 Python.org 发布的 3.15.2 iOS XCFramework。宿主在后台工作线程用 isolated 配置初始化解释器，运行预先选定的 App 资源模块，再关闭解释器。解释器只使用 App 内标准库、模块和依赖目录。 [CPython iOS 嵌入文档](https://docs.python.org/3.15/using/ios.html)

备用构建固定为 BeeWare Python-Apple-support `3.14-b14`，提交 `75a4c3dcb4a338aba8528cd8145b01da0857db9e`，解释器运行版本为 `3.14.10`。归档 SHA-256 为 `703ff822529f46edcbcd8b88096b2544f6990f3109ad38b4b4b61bb489a7c1ee`，构建附有 CPython 和 BeeWare 的许可证。 [BeeWare 发行记录](https://github.com/beeware/Python-Apple-support/releases/tag/3.14-b14) · [PyPA 校验值](https://github.com/pypa/cibuildwheel/blob/main/cibuildwheel/resources/build-platforms.toml) · [CPython 许可证](https://docs.python.org/3.14/license.html)

先前两个 arm64 产物的 BeeWare 框架 `Info.plist` 标为 `3.14.9`，二进制版本与 iOS 解释器实测均为 `3.14.10`。

## 宿主接入

将 [CPython 适配源码](../Examples/CPythonSmoke) 中的 `DSHBundledPython.h`、`DSHBundledPython.m` 和 `DSHPythonHostTool.swift` 纳入宿主目标，在 Swift 桥接头导入 `DSHBundledPython.h`。按示例工程嵌入框架，并将纯 Python 标准库放入 `PythonResources/stdlib`，将 `dsh_python_runner.py` 与宿主预先选定的模块放入 `PythonResources/app`。模块的 `main()` 可以使用 `sys.stdin`、`sys.argv`、`sys.stdout` 和 `sys.stderr`，通过整数返回退出码。

```swift
let runner = DSHBundledPython(module: "dsh_cpython_fixture")
let tool = runner.tool(
    name: "host_python_counter",
    description: "Count characters in UTF-8 input."
)
```

打开 DSH scope 时注册此工具，通过 `DSHHostToolDispatcher` 处理鉴权事件。模型只能提交 UTF-8 文本作为标准输入。通过审批后，宿主才调用 Python，并以 JSON 返回退出原因、退出码、独立的标准输出、标准错误和截断状态。模块名、参数以及运行时限由宿主配置。标准输入上限 32 KiB，每条输出流最多 8 KiB，进程内一次运行一个 Python 调用。

Swift 任务取消会通知解释器停止，在 Python 执行到可跟踪的代码时生效。时限也由这一机制检查。宿主选择可以协作取消的纯 Python 模块，并负责审核模块的数据访问。此执行边界使用 iOS App 沙盒和可信随包代码，App 内的 Python 模块共享该沙盒。 [CPython C 跟踪接口](https://docs.python.org/3.14/c-api/profiling.html) · [App Store 审核规则](https://developer.apple.com/app-store/review/guidelines/)

## 构建时安装纯 Python 依赖

`scripts/stage-ios-python-packages.py` 在构建机调用 pip，把审核过的纯 Python wheel 暂存到新的 `PythonResources/packages`。锁文件逐项记录发行包名、版本、wheel 文件名、SHA-256、许可证和可选的直接下载地址。安装逐个核对文件摘要和 wheel 元数据，只使用本地文件。构建通过后保留该目录以及随包的锁文件、发行元数据和许可证，随 App 一起打包。由宿主在用户批准后调用的可信模块可正常导入这些包。 [pip 哈希校验与二进制安装](https://pip.pypa.io/en/stable/topics/secure-installs/) · [CPython iOS 包打包说明](https://docs.python.org/3.14/using/ios.html#packaging-python-code)

宿主在锁中显式列出完整依赖集合，包括运行时需要的传递依赖。脚本只接受 `py*-none-any` wheel，拒绝原生二进制、安装启动钩子及会重定位到其他目录的 wheel 内容。`--fetch` 可提前取回缺少的锁定 wheel。wheelhouse 已准备好时，省略该选项即可离线安装。使用带 pip 的构建机 Python 执行。

```bash
lock="Examples/CPythonSmoke/python-packages.lock.json"
scripts/stage-ios-python-packages.py --fetch "$lock" /path/to/wheelhouse /path/to/first-build/PythonResources/packages
scripts/stage-ios-python-packages.py "$lock" /path/to/wheelhouse /path/to/offline-build/PythonResources/packages
```

示例固定使用 MIT 许可的 `wcwidth==0.2.14`。验证工具读取中文输入，使用随包 wheel 计算终端宽度，并核对导入路径。设置 `DSH_PYTHON_PACKAGES_OFFLINE=1` 可让示例只使用 CPython 缓存目录下的 `wheels`，设置 `DSH_PYTHON_BUILD_EXECUTABLE` 可选用构建机上的 Python。 [wcwidth 发布与 wheel 摘要](https://pypi.org/pypi/wcwidth/0.2.14/json)

## 在 iOS 内离线安装

`DSHOfflinePythonPackages` 使用 PyPA pip `26.2.2`，在内嵌 CPython 工作线程独立安装 `idna==3.11` 与 `wcwidth==0.2.14`。官方 3.15.2 和 BeeWare 备用包携带同一份上游 pip wheel。构建时核对 SHA-256、保留许可证并去除 Windows 启动器。宿主在构建时审核和打包每个锁定的纯 Python wheel。设备执行固定的 `install --no-index --no-deps --require-hashes --only-binary=:all: --no-compile`，校验安装文件后原子发布到账号和工作区的私有目录。代码导入前再次与原始 wheel 核对，并拒绝包含额外文件或链接的安装。 [端内依赖锁](../Examples/CPythonSmoke/python-offline-packages.lock.json) · [pip 26.2.2](https://pypi.org/project/pip/26.2.2/) · [idna 3.11](https://pypi.org/project/idna/3.11/#files) · [wcwidth 0.2.14](https://pypi.org/project/wcwidth/0.2.14/#files)

`catalog().entries` 列出预装目录的包名、版本、许可证及当前范围的安装状态。宿主展示用户选定的依赖并获得确认后，按目录 ID 调用 `install(_:)` 或 `remove(_:)`。`encodeDomain(_:)` 使用本机安装的 IDNA 离线处理域名。宿主也可以注册 `idnaTool()`，让 DSH 在普通工具审批后调用这一转换。安装和移除使用宿主界面与 API。CPython 任务沿用原有时限、取消和工作线程，审计钩子封锁网络、子进程和额外的 `ctypes` 原生装载。工作区和模型参数不能指定 wheel 路径或 pip 选项。 [Swift 接口](../Examples/CPythonSmoke/DSHPythonHostTool.swift) · [pip 可复现安装](https://pip.pypa.io/en/stable/topics/secure-installs/) · [审核规则 2.5.2](https://developer.apple.com/app-store/review/guidelines/#software-requirements)

`workspaceWheels()` 核验当前范围内已安装的每个包，并向选中的工作区 Python 执行环境提供有界的原版 wheel 快照。既有的 `workspaceIDNAWheel()`、默认 IDNA 安装接口和 IDNA 安装路径继续可用。 [工作区接入](workspace-python-ios.md#使用已安装的离线-python-包)

暂存时使用 `DSH_INCLUDE_OFFLINE_PIP=1`。在 Xcode 复制资源后调用 `scripts/embed-cpython-offline-pip-ios.sh`，传入同一份固定的 `Python.xcframework`，并加载暂存时生成的输入与输出清单。该脚本以 iOS Framework 与 `.fwork` 布局嵌入 pip 依赖的 CPython 标准库模块，并保留其 Expat 和 HACL* 通告。签名使用宿主 App 的构建设置。设备发行包中的第三方 wheel 是纯 Python。 [CPython 二进制扩展布局](https://docs.python.org/3.14/using/ios.html#binary-extension-modules) · [示例 XcodeGen 配置](../Examples/CPythonSmoke/project.yml) · [Expat 通告](https://github.com/python/cpython/blob/v3.14.10/Modules/expat/COPYING) · [HACL* 通告](https://github.com/python/cpython/blob/v3.14.10/Modules/_hacl/Hacl_Hash_SHA2.c)

## 构建与验收

在 macOS 配置 Xcode、XcodeGen 2.49.1、Node 24.23.0 和本项目 NodeMobile XCFramework。脚本固定并核验 CPython 依赖，暂存锁定的 DSH Engine，把构建及报告留在输出提示中的 `.artifacts/cpython-ios-…` 目录。 [Node 构建说明](node-ios.md)

```bash
# Build, install and run on the selected simulator.
scripts/smoke-cpython-ios.sh <simulator-UDID>

# Build the unsigned arm64 iPhoneOS app.
scripts/smoke-cpython-ios.sh --device-build
```

- iPhone 17 Pro Max 模拟器（iOS 26.3.1）通过 CPython 3.14.10、隔离配置、UTF-8 标准输入、独立输出流、非零退出码、截断、超时、取消与后续运行。合成模型通过官方 DSH 工具请求发起两轮。拒绝时宿主没有执行 Python，批准后模型校验了真实 CPython 生成的中文统计、标准错误，以及随包 `wcwidth` 计算的终端宽度。
- 构建机验证了首次取回和本地离线安装，确认打包保留许可证。修改缓存 wheel 后，SHA-256 校验失败并且没有发布不完整的依赖目录。
- iPhoneOS arm64 无签名构建与动态链接通过，App 最低系统版本为 iOS 17.0。设备包内已核对 `wcwidth` 和许可证。真机签名、安装与执行仍待验收。
- iPhone 17e 模拟器（iOS 26.3）通过端内实际 pip 安装、导入、同范围重复读取、工作区隔离、移除和重装。合成模型验证 DSH 拒绝和批准使用新安装的包。
- iPad Pro 模拟器（iPadOS 26.3.1）通过 IDNA 与 `wcwidth` 的独立原生安装和移除，并在隔离的工作区 Python 中调用两个包。

端内也可从 Files 选择自带的纯 Python wheel。宿主用 `reviewWheel(from:in:)` 截取用户选择的文件，验证 wheel 标签、包名、版本、文件清单、工作区 Python 版本及必需依赖，然后让用户核对 SHA-256。确认后 `install(_:)` 将同一份字节按摘要交给内嵌 pip。安装校验通过后原子发布原版 wheel、锁和安装目录。当前范围内的 `catalog()` 将其标为 `imported`，`remove(_:)` 会从该范围撤下整个包。可按同一摘要重试，安装其他版本前先移除旧版。 [Wheel 格式](https://packaging.python.org/en/latest/specifications/binary-distribution-format/) · [pip 校验](https://pip.pypa.io/en/stable/topics/secure-installs/)

用户引入的代码在独立的 CPython WebAssembly 工作区脚本环境中导入，依赖文件只读。端内目录接受无必需传递依赖的电子归档，单个压缩文件最多 128 KiB，解压总量最多 4 MiB。安装器仅处理 Files 选择后的快照。通用 Python 命令行、在线索引、自动依赖解析和原生扩展安装待接入。iOS 上游 CPython 以嵌入模式执行，`venv` 模块在 iOS 不受支持。 [工作区 Python](workspace-python-ios.md) · [CPython iOS 运行方式](https://docs.python.org/3.14/using/ios.html) · [venv 平台支持](https://docs.python.org/3.14/library/venv.html)

## Python.org 3.15.2 独立验证

独立构建可选用 Python Software Foundation 发布的 3.15.2 iOS XCFramework。暂存校验归档 SHA‑256 `0f9fc7f61ceb8278a69fc7ec6089aad81789a96fa42f31cfe6d2f5f860d20a62`，并核对设备和模拟器的 CPython 头文件版本。默认来源是 Python.org。设置 `DSH_CPYTHON_USE_MIRROR=1` 时改用镜像，继续按同一 SHA‑256 校验。固定归档已在缓存时可开启 `DSH_CPYTHON_OFFLINE=1`。两个已审核 wheel 已在缓存时可开启 `DSH_PYTHON_PACKAGES_OFFLINE=1`。 [官方发布](https://www.python.org/downloads/release/python-3152/) · [iOS 嵌入文档](https://docs.python.org/3.15/using/ios.html)

```sh
DSH_CPYTHON_VERSION=3.15.2 DSH_INCLUDE_OFFLINE_PIP=1 \
  scripts/stage-cpython-ios.sh <new-staging-directory> <trusted-bundled-module.py>
DSH_CPYTHON_VERSION=3.15.2 scripts/smoke-cpython-ios.sh <booted-simulator-UDID>
```

在已有 arm64 模拟器产物时，可向同一测试脚本提供 `DSH_CPYTHON_SMOKE_REUSE_APP` 和 `DSH_CPYTHON_SMOKE_REUSE_PRODUCTS`。此流程用 APFS 克隆复用 NodeMobile、引擎和资源，以选定的 CPython 头文件及框架重新链接独立验证 App。完整 App 以 3.15.2 为默认原生解释器，`DSH_CPYTHON_VERSION=3.14.10` 可选用 BeeWare 备用。工作区脚本使用 Pyodide 内的 CPython 3.14.2。

```sh
products="$PWD/.artifacts/verification-simulator/Build/Products/Debug-iphonesimulator"
DSH_CPYTHON_VERSION=3.15.2 \
DSH_CPYTHON_SMOKE_REUSE_APP="$products/DSHVerification.app" \
DSH_CPYTHON_SMOKE_REUSE_PRODUCTS="$products" \
  scripts/smoke-cpython-ios.sh <booted-simulator-UDID>
```

官方归档的 `ensurepip` 目录提供 pip 26.2.2 纯 Python wheel，wheel 的 SHA‑256 与现有锁一致。暂存仅解包审核过的 pip 文件与许可。iOS 端根据随包锁离线安装固定依赖。标准库目录省略运行时 `ensurepip`。3.15 版使用 `cpython-315` 的 `.fwork` 与 `.origin` 对应 25 个标准库扩展框架，其中 `_math_integer` 是现有离线 pip 执行路径在 3.15 中新增的模块。 [CPython ensurepip 源码](https://github.com/python/cpython/blob/v3.15.2/Lib/ensurepip/__init__.py)

iPad Pro（iPadOS 26.3）实测 3.15.2 在隔离解释器中执行、限制输出、取消与超时后恢复、加载随包 `wcwidth`、用真实 pip 离线安装和移除 `idna`，以及 DSH 审批后的工具调用。arm64 iPhoneOS 切片通过宿主 Objective‑C 编译，25 个扩展完成设备布局暂存。签名真机验收待完成。

BeeWare 3.14.10 通过独立离线暂存回归，生成的扩展清单与此前的 3.14.10 通用构建一致。
