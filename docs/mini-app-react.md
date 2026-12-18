# 离线 React Mini App

宿主可选择加入 React 编译资源，把用户选取的 JSX、TSX、TypeScript 或 JavaScript 转为现有的静态 Mini App 包。静态 HTML 包沿用原来的打开和安装方式。已编译的包也能由现有查看器打开，宿主在导入源文件时才需要编译资源。

## 配置宿主

构建使用 React 和 React DOM 18.3.1、Scheduler 0.23.2、Sucrase 3.35.1。锁文件固定编译器、解析器和传递依赖，安装时禁用生命周期脚本。脚本根据实际打包的模块生成许可目录和清单。React 运行时还在 JavaScript 文件内保留三个运行库的许可证，因此导出的静态 Mini App 内也有许可文本。 [依赖锁](../tooling/mini-app-react/package-lock.json)

```bash
bash scripts/build-mini-app-react-assets.sh .artifacts/ReactMiniAppAssets
# 同一缓存可以用于后续离线构建。
DSH_MINI_APP_OFFLINE=1 bash scripts/build-mini-app-react-assets.sh .artifacts/ReactMiniAppAssetsOffline
```

把生成的 `ReactMiniAppAssets` 目录作为宿主 App 的资源目录。可用 `DSH_MINI_APP_NPM_CACHE` 指定 npm 缓存。Swift 核对两份 JavaScript 的 SHA-256 后才加载资源。 [构建脚本](../scripts/build-mini-app-react-assets.sh) · [宿主接口](../Sources/DSHRuntime/DSHMiniAppCompiler.swift)

```swift
let source = try DSHMiniAppSourcePackage(archive: selectedFileData)
let assets = Bundle.main.bundleURL.appendingPathComponent("ReactMiniAppAssets")
let compiler = try DSHMiniAppCompiler(assetsDirectory: assets)
let package = try await compiler.compile(source)
let store = try DSHMiniAppStore.scoped(to: accountID)

// 在宿主获得用户同意后调用。
let route = try await store.install(package)
let viewer = try await DSHMiniAppViewer.open(route, store: store)
```

## 完整版验证 App

完整版的准备脚本会校验并随包提供编译器、React 运行时和许可证。有已生成的缓存时使用它，也可以基于锁文件重新构建。

从菜单打开「Mini App 工作室」。可以编辑计数器示例的入口源码，从 Files 导入 JSX、TSX、JavaScript、TypeScript 单模块，或导入带多个模块和静态资源的源包 JSON。先编译，再核对应用名称和版本，点「安装并预览」或「更新并预览」。应用保存在工作室当前账号范围，预览使用现有离线 Mini App 查看器。

### 从快捷指令打开

「Open Mini App」同时列出共享目录和默认本地工作室中的已安装应用。选择器用「Mini App 工作室」副标题标识工作室项目。两处若有相同应用 ID，它们会作为独立实体打开各自的页面。已保存的共享项目快捷指令沿用原标识，检索范围固定为这两个目录。 [Apple AppEntity 文档](https://developer.apple.com/documentation/appintents/appentity)

在 iPhone 17e（iOS 26.3）模拟器上直接执行了 App Intent，验证旧项目打开、工作室 JSX 项目渲染、同 ID 区分、私有账号隔离，以及删除工作室项目后对旧快捷指令的处理。

## 源包和执行范围

- `DSHMiniAppSourcePackage` JSON 使用 `formatVersion: 1`、现有的 `manifest`、`entryModule` 和按路径存放 UTF-8 源码的 `modules` 字典。`assets` 使用 base64，可随包提供 CSS、图片、字体及 JSON 数据。`stylesheet` 可选，指定首个本地 CSS。编译后的页面提供 `#root`。
- 模块支持带扩展名的包内相对导入，以及 `react`、`react-dom`、`react-dom/client`、`react/jsx-runtime` 和 `scheduler`。包最多 32 个源文件，单文件最多 128 KiB，源码总量最多 512 KiB。TypeScript 转换只擦除类型。动态导入、任意 npm 包、远程地址、访问包外的路径和 Node 核心模块不在导入范围内。
- JavaScriptCore 只执行固定编译器，将源代码作为字符串解析和转换。运行时在普通离线查看器中执行转换后的产物，沿用每个实例的临时 WebKit 数据、资源策略和导航限制。查看器没有为 React 添加原生消息桥。App Store 分发由宿主按实际提供内容对应 Apple 4.7 的要求。 [Apple App Store 审核规则](https://developer.apple.com/app-store/review/guidelines/#third-party-software)

```tsx
import { createRoot } from 'react-dom/client';
import { useState } from 'react';

function Counter() {
  const [count, setCount] = useState<number>(0);
  return <button onClick={() => setCount(count + 1)}>{count}</button>;
}

createRoot(document.getElementById('root')!).render(<Counter />);
```

## 验证

```bash
DSH_MINI_APP_OFFLINE=1 bash scripts/smoke-mini-apps-ios.sh <iPad-simulator-UDID>
```

2026-12-13 在 iPad Pro 11 英寸（M5）、iPadOS 26.3.1 模拟器上通过 21 项。验收覆盖旧静态包、React JSX 和 TSX、独立 TypeScript 模块、Hook 点击更新、Scheduler、本地 CSS、非法导入和语法错误。回环网络夹具只收到正常对照请求，React 的网络和图片请求均被隔离策略拒绝。签名真机尚未实测。

完整版工作室的同一导入、构建和发布路径也在 iPhone 17e（iOS 26.3）通过五项检查，覆盖随包 React/Scheduler、显式发布、点击及同 ID 更新。
