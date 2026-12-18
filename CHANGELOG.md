# Release notes · 版本记录

## 0.3.0-rc.2

The iOS SDK and the embedded DeepSeek Harness both use version `0.3.0-rc.2`. The engine, Swift API and dependency versions are unchanged from SDK `0.3.0-rc.1`.

- Rebuilt NodeMobile 24.23.0 for arm64 devices and simulators. The new binaries remove build-machine paths from debug information and OpenSSL module settings. The packaging script now rejects known local path markers.
- Added dependency notices and standalone Swift checks for the delivered framework, tool approvals, session recovery and MCP revocation.
- To update an existing app, replace the SDK dependency and rebuild the app. Old archives and installed binaries still contain the previous framework.

SDK 和内嵌的 DeepSeek Harness 现均为 `0.3.0-rc.2`。本次重建两个 arm64 切片，移除了调试信息和 OpenSSL 配置中的构建机路径，补充依赖许可，并在打包前检查路径。Swift 接口、上游引擎和依赖版本保持不变。更新项目依赖后需重新构建 App，旧归档及已安装的 App 不会自动变更。

[Build and verification](docs/node-ios.md#隔离构建) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Simulator checks](docs/dsh-0.3-ios-verification.md)
