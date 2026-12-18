# 连接器品牌图标

Swift Package 的 `DSHConnectorIcons` 产品提供 GitHub、Google Drive、Linear 和 Notion 四个随包矢量图标。宿主按其已经配置的连接器选择对应品牌。`DSHConnectorBrandIcon` 可放入 SwiftUI 列表，辅以无障碍名称。UIKit 宿主可以使用 `DSHConnectorBrand.image`。

```swift
import DSHConnectorIcons

Label {
    Text(DSHConnectorBrand.github.name)
} icon: {
    DSHConnectorBrandIcon(.github)
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
}
```

SVG 来自 Simple Icons `16.37.0` 的 npm 发布包，Xcode 编译为离线 Asset Catalog。随包保留 CC0 1.0 文件、版本、下载地址、SHA-512 和图标列表。品牌名称和图形仍受各品牌的商标规则约束。 [Simple Icons CC0](https://github.com/simple-icons/simple-icons/blob/develop/LICENSE.md)

```sh
mkdir -p .artifacts/simple-icons-16.37.0
curl -fsSL https://registry.npmjs.org/simple-icons/-/simple-icons-16.37.0.tgz -o .artifacts/simple-icons-16.37.0/icons.tgz
python3 scripts/stage-connector-icons.py .artifacts/simple-icons-16.37.0/icons.tgz .artifacts/simple-icons-16.37.0/check
diff -qr Sources/DSHConnectorIcons/Resources .artifacts/simple-icons-16.37.0/check
```

iPhone 模拟器从通用验证 App 的实际资源包成功读取全部四个图标。
