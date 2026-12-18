# 将预审的 npm 包打包给 iOS

同一个离线构建命令支持宿主预审的 `diff@9.0.0`（BSD-3-Clause）和 `semver@7.8.6`（ISC）。构建先校验 npm 归档 SHA-512，再检查包标识、模块格式、依赖声明和每个选定文件的 SHA-256。生成的 JSON 包包含完整许可证和来源摘要。`diff` 使用原版 UMD 工厂的 CommonJS 导出。`semver` 使用 20 个原版 CommonJS 模块，仅解析锁中逐文件允许的包内导入。 [diff 锁](diff-9.0.0.json) · [semver 锁](semver-7.8.6.json)

在开发机取得锁文件注明的归档，再离线转换。

```sh
node scripts/build-quickjs-npm.mjs diff diff-9.0.0.tgz npm-text-diff.json
node scripts/build-quickjs-npm.mjs semver semver-7.8.6.tgz npm-semver.json
```

旧命令 `build-quickjs-npm-diff.mjs` 生成相同的文本差异归档。新增可兼容的已审查包时，需要在构建器登记精确锁、模块闭包和产品适配器。构建只读选定的包成员，运行时权限仍由 QuickJS 宿主控制。

在验证 App 的「本机 JavaScript 插件」中导入生成的 JSON，预览后安装并启用。宿主也可以把生成文件加入自己的签名插件目录。DSH 每次运行沿用工具审批。将下述 JSON 对象序列化后传给工具的 `stdin`。

## 文本差异

工具名为 `host_javascript_plugin_npm_text_diff`。

```json
{"operation":"lines","before":"title\n旧文\n","after":"title\n新文\n"}
```

`lines` 返回原版 `diffLines` 的变更记录。`unified` 使用相同的参数结构，返回统一补丁。`apply` 接收 `before` 和 `patch`，在内存中返回应用后的文本或冲突。输入、编辑距离、用时和输出受限，超限返回完整的 JSON 错误。 [上游 jsdiff 文档](https://github.com/kpdecker/jsdiff/blob/master/README.md)

## npm 版本范围

工具名为 `host_javascript_plugin_npm_semver`。

```json
{"operation":"maxSatisfying","range":"^1.2","versions":["1.4.0","1.9.4","2.1.0"]}
```

`maxSatisfying` 返回最高匹配候选，无匹配时返回 `null`。`satisfies` 接收 `range` 和 `version`，返回布尔值。需要纳入预发行版本时，可显式传 `includePrerelease: true`。 [上游 node-semver 文档](https://github.com/npm/node-semver) · [QuickJS 宿主接入](../../docs/quickjs-ios.md) · [签名目录](../../docs/quickjs-plugin-catalog-ios.md)

## 原生 QuickJS 验证

使用 [固定 QuickJS 发行包](../../docs/quickjs-ios.md) 解包后的源码目录运行下列命令。测试通过项目的 Objective-C QuickJS 桥运行生成文件，覆盖 Unicode 行差异、统一补丁、应用、冲突、边界和篡改归档拒绝。

```sh
quickjs_source=/path/to/quickjs-2026-06-04
build=$(mktemp -d)
for part in quickjs cutils dtoa libregexp libunicode; do
  xcrun clang -std=gnu11 -D_GNU_SOURCE '-DCONFIG_VERSION="2026-06-04"' \
    -I"$quickjs_source" -c "$quickjs_source/$part.c" -o "$build/$part.o"
done
xcrun clang -fobjc-arc -IOptional/QuickJS -I"$quickjs_source" \
  Optional/QuickJS/DSHQuickJS.m tooling/quickjs-npm/RunQuickJSPlugin.m \
  "$build"/*.o -framework Foundation -o "$build/run-quickjs"
DSH_QUICKJS_NPM_TARBALL="$PWD/diff-9.0.0.tgz" \
  DSH_QUICKJS_SEMVER_TARBALL="$PWD/semver-7.8.6.tgz" \
  DSH_QUICKJS_NPM_TEST_RUNNER="$build/run-quickjs" node --test tooling/quickjs-npm/{diff,semver}.test.mjs
```

macOS 原生 QuickJS 验证通过。Swift 插件库也实测了两个归档共存，保存启用状态后重新读取并执行版本选择。

在已启动的模拟器上，两个包都可复用 `scripts/smoke-quickjs-ios.sh` 生成的独立 App 产品目录。下面的脚本校验 QuickJS 源归档并编译小型宿主，复用已构建的 DSH 引擎和 NodeMobile。测试用合成模型在回环地址验证 DSH 审批、导入默认停用、启用和拒绝，并按包验证文本差异或版本匹配结果。需要为并行任务预留空间时，可设置 `DSH_SMOKE_MIN_FREE_KIB`，脚本会在构建及安装前检查本次指定的门槛。

```sh
scripts/smoke-quickjs-npm-ios.sh diff <simulator-UDID> \
  <QuickJSSmoke-build>/Build/Products/Debug-iphonesimulator \
  quickjs-2026-06-04.tar.xz npm-text-diff.json
scripts/smoke-quickjs-npm-ios.sh semver <simulator-UDID> \
  <QuickJSSmoke-build>/Build/Products/Debug-iphonesimulator \
  quickjs-2026-06-04.tar.xz npm-semver.json
```

文本差异包已在 iPhone Air（iOS 26.3.1）通过验收。模拟器里运行的是同一份生成归档。

为缩小模拟器测试包，可设置 `DSH_QUICKJS_NPM_ENGINE=host`。DSH 引擎由 Mac 上的 Node.js 24.23.0 通过回环地址提供，Swift 插件库、宿主工具及 QuickJS 在模拟器内运行。默认复用指定构建目录已有的 Engine 脚本，也可通过 `DSH_QUICKJS_NPM_ENGINE_SCRIPT` 指定另一份已准备好的 DSH 引擎入口。

```sh
DSH_QUICKJS_NPM_ENGINE=host scripts/smoke-quickjs-npm-ios.sh semver <booted-simulator-UDID> \
  <QuickJSSmoke-build>/Build/Products/Debug-iphonesimulator \
  quickjs-2026-06-04.tar.xz npm-semver.json
```

`semver@7.8.6` 已使用此模式在 iPad Pro（iPadOS 26.3.1）通过实测。Swift 插件库导入原始归档并默认停用，启用后由实际 DSH 工具审批触发 QuickJS。四轮分别验证拒绝、范围匹配、最高匹配版本和显式纳入预发行版本。
