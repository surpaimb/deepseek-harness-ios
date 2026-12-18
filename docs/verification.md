# 验证 SDK

先按[源码开发指南](developing-ios.md)准备工具链。Node 测试使用锁定版本及本地夹具。Swift 测试运行在支持该包的 Apple 平台。

```sh
swift test
(cd engine && npm ci --ignore-scripts --no-audit --no-fund && npm test)
```

[验证 0.3 归档](dsh-0.3-ios-verification.md)时，从新的 App 目录安装，核对引擎及运行时的精确版本。模拟器请使用合成模型。真实账号和签名设备需要单独的权限、凭据与撤销验证。提交问题时只提供系统版本、失败步骤和脱敏状态，省略工作区路径、设备标识、会话内容和凭据。
