# 本机公式排版

宿主可选用 Swift Package 的 `DSHMath` 产品。`DSHMathReply` 显示普通文本和 KaTeX 公式，接受 `$…$`、`$$…$$`、`\(…\)`、`\[…\]` 四种定界符。反引号代码和围栏代码按原文显示。通用验证 App 的会话文本包含公式标记时，可从公式按钮打开此视图。 [KaTeX v0.18.7](https://github.com/KaTeX/KaTeX/releases/tag/v0.18.7)

```swift
import DSHMath

DSHMathReply(assistantText)
```

渲染使用离线 WebKit 及专用的资源 URL 方案。文本传入 JavaScript 的字符串参数，原文写入文本节点。KaTeX 的 `trust` 关闭，限制宏展开次数和样式大小。页面资源限制为包内的脚本、样式和字体，MathML 保留在显示结果中。单次视图最多处理 64 KiB 的 UTF-8 文本。 [KaTeX 安全选项](https://katex.org/docs/security)

## 依赖与复现

包内的 `katex.min.js`、`auto-render.min.js`、WOFF2 字体和 MIT 许可来自 KaTeX `0.18.7` 的官方 npm 包。构建脚本验证固定的 SHA-512，并从样式里去掉未打包的 WOFF 和 TTF 备选项。 [KaTeX 字体格式](https://katex.org/docs/font#kinds-of-fonts-used)

```sh
mkdir -p .artifacts/katex-0.18.7
curl -fsSL https://registry.npmjs.org/katex/-/katex-0.18.7.tgz -o .artifacts/katex-0.18.7/katex-0.18.7.tgz
python3 scripts/stage-katex-assets.py .artifacts/katex-0.18.7/katex-0.18.7.tgz .artifacts/katex-0.18.7/assets-check
diff -qr Sources/DSHMath/Resources/katex .artifacts/katex-0.18.7/assets-check
bash scripts/smoke-math-ios.sh <simulator-UDID>
```

iPhone 17 Pro Max 模拟器通过七项检查。已核对 KaTeX 版本、包内字体加载、行内与块级公式、中文及 `\boxed`、`\xrightarrow`、代码原文、HTML 字面显示和禁用外部链接。
