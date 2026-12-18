# iOS 原生公式排版

`Optional/NativeMath` 是可选 Swift Package。把该目录作为本地包加入 iOS 宿主，链接 `DSHNativeMath`，即可用 SwiftMath 将单个 LaTeX 公式排版为 UIKit 视图。默认 Swift Package 支持离线解析。安装可选包时，SwiftPM 按锁文件解析上游 `1.7.3` 和提交 `fa8244ed032f4a1ade4cb0571bf87d2f1a9fd2d7`。渲染阶段使用 App 内字体及资源。 [SwiftMath 1.7.3](https://github.com/mgriebling/SwiftMath/releases/tag/1.7.3) · [依赖锁](../Optional/NativeMath/Package.resolved)

```swift
import DSHNativeMath

let formula = DSHNativeMathFormula(#"\frac{1}{2}+x^2"#, mode: .display)
let formulaView = formula.view
```

传入不带外层定界符的 LaTeX，并在界面显示期间保留 `formula`。原生视图提供公式自身尺寸，`nativePointSize` 可设置字号。`.inline` 对应行内排版。`backend` 是 `.swiftMath` 或 `.kaTeX`，宿主可据此安排视图尺寸。示例 App 展示了 SwiftUI 中嵌入 UIKit 视图的方法。

单个公式优先使用 SwiftMath。原生入口有 1 KiB 输入、括号分组深度和控制命令数量上限，避免在界面线程处理过长内容。SwiftMath 未识别的字符或命令、无法解析的表达式，以及超过原生入口界限的公式，由 `DSHMathRenderer.displayFormula` 使用离线 KaTeX 渲染。中文、`\xrightarrow` 和 `\boxed` 的公式走这条路径。KaTeX 禁用受信任的外部命令，并沿用现有的大小和宏展开限制。整条会话回复可用 [DSHMathReply](math-rendering.md) 渲染。

完整验证 App 从回复中抽取公式，跳过反引号和围栏代码。公式面板逐项使用 SwiftMath 或 KaTeX，并可切回整条回复。准备脚本将 SwiftMath 的提交锁写入生成的 Xcode 工作区。 [固定依赖](../Optional/NativeMath/Package.resolved)

## 许可

上游 `SwiftMath` 许可证为 MIT，资源包含 MathChat 的 iosMath MIT 许可。上游字体包的 12 个 OTF 原样嵌入。Latin Modern Math 与 TeX Gyre Termes Math 使用 GUST Font License，其余字体按各自的 OFL 声明分发。可选包同时附 MIT、GUST、LPPL 1.3c、SIL OFL 1.1、原版 STIX 声明及从 OTF 名称表核对的逐字体权利信息。宿主可通过 `DSHNativeMathFormula.licenseDirectory` 在 App 中访问这些文件。 [上游字体文件](https://github.com/mgriebling/SwiftMath/tree/fa8244ed032f4a1ade4cb0571bf87d2f1a9fd2d7/Sources/SwiftMath/mathFonts.bundle) · [随包字体声明](../Optional/NativeMath/Sources/DSHNativeMath/Licenses/Font-Notices.txt)

## 构建与测试

```sh
swift package --package-path Optional/NativeMath resolve
scripts/smoke-native-math-ios.sh <simulator-UDID>
scripts/smoke-native-math-ios.sh --device-build
```

测试脚本使用 XcodeGen 2.49.1 或更新版本、Python 3 和 Xcode。分别核对锁定的 SwiftMath 版本、包内 12 个 OTF 和许可文件，并构建独立示例。iPhoneOS 验证目标最低 iOS 17，原生适配包最低 iOS 15。

- iPhone 17e 的 iOS 26.3.1 模拟器通过九项检查。行内与块级公式实际绘制出字形像素，中文、箭头和边框命令通过 KaTeX 生成 MathML，同时核对了无障碍标签、禁止外链、字体许可打包和原会话文本的混排。
- Xcode 27.2 的 arm64 iPhoneOS 无签名构建通过，App 内核对了 12 个上游字体和许可文件。签名安装和真机视觉验收仍待实测。
