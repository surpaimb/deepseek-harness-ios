# dsh-ios-runtime

**Run DeepSeek Harness inside an iPhone or iPad app.** Use Swift to stream replies, ask permission before a tool reads a file, and resume the conversation after relaunch.

[简体中文](README.zh-CN.md) · [Run the simulator example](docs/ios-quickstart-en.md) · [npm](https://www.npmjs.com/package/dsh-ios-runtime) · [Issues](https://github.com/surpaimb/deepseek-harness-ios/issues) · [Third-party notices](THIRD_PARTY_NOTICES.md)

This independent SDK embeds [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) and NodeMobile in your app process. Your app supplies its UI, accounts, approvals and model configuration. Inference runs on the configured service. Prompts and approved tool results can reach that service. Local sessions work without a desktop DSH host.

## Resume a conversation after relaunch

In this iPhone simulator recording, the app and the mock model service both restart. The follow-up question omits the meeting place. The mock service reads it from the session history in the new request. Watch for the same session fingerprint, `875B4117`, on both launches.

https://github.com/user-attachments/assets/622e0a6f-2bf6-4163-a348-0c0aa252bb48

[Download the MP4](https://github.com/surpaimb/deepseek-harness-ios/releases/download/v0.3.0-rc.2/dsh-ios-demo.mp4) · 26 seconds · Chinese captions · Mock model · Startup waits shown at 10× speed

A separate Swift demo app sends two scripted prompts. The [quickstart](docs/ios-quickstart-en.md) uses a simpler UI and a fixed reply.

## Install the 0.3 preview

SDK `0.3.0-rc.2` embeds DSH `0.3.0-rc.2` and NodeMobile `24.23.0`. Both framework slices have been rebuilt to remove build-machine paths. [Release notes](CHANGELOG.md) · [Build a local archive](docs/node-ios.md#隔离构建)

The npm `next` tag tracks the preview. The stable `latest` tag stays on `0.2.0`. Pin the version below to reproduce this build.

On a Mac with Xcode and Node.js 18+, run these commands in your **app project**. Run `npm init -y` first if it has no `package.json`.

```sh
npm install --save-exact dsh-ios-runtime@0.3.0-rc.2
./node_modules/.bin/dsh-ios-runtime prepare
```

In Xcode, choose **File → Add Package Dependencies → Add Local**, select `node_modules/dsh-ios-runtime/SDK` and link **DSHLocalRuntime** to your app target. npm delivers the prebuilt engine. SwiftPM links it. Commit `package.json` and `package-lock.json` so CI can install the same version with `npm ci`.

**Try it without an API key.** The [SwiftUI example](docs/ios-quickstart-en.md) uses a loopback model fixture. Run it twice to see a new session and a resumed session. You need an Apple Silicon simulator. The SDK targets iOS/iPadOS 15+ and includes arm64 device and simulator slices.

## What the app controls

| Task | SDK entry point | Host responsibility |
| --- | --- | --- |
| Stream a conversation | `openACP(scope:)`, `session/update` | Render text, store the scoped session ID and restore UI history |
| Approve a tool | `session/request_permission` | Show the operation and target, return the user's choice once |
| Connect MCP tools | `openClient(scope:)`, `featureSupport()` | Review endpoints, grant access and handle revocation |
| Run a read-only program | Optional `DSHQuickJSPTC` | Select a preset, approve individual calls and reset session state |

iOS limits background execution, processes and cross-app access. Desktop helpers require a separate service. Some features need additional app permissions or credentials. Check support at runtime. Simulator tests and signed-device results are tracked separately.

## Explore the project

- [Swift client](Examples/Quickstart/AppACP.swift) · [App example](Examples/Quickstart/QuickstartApp.swift) · [ACP protocol](https://agentclientprotocol.com/protocol/v1/overview)
- [0.3 capability matrix](docs/dsh-0.3-ios-capabilities.md) · [Test records](docs/dsh-0.3-ios-verification.md) · [Build from source](docs/developing-ios.md) (Chinese)
- [SDK packaging](docs/runtime-distribution-ios.md) · [Pinned upstream inputs](engine/upstream-lock.json) · [Engine lockfile](engine/package-lock.json)

The root Swift package is for source builds. The npm SDK includes NodeMobile 24.23.0 and the bundled engine. Optional examples have their own build requirements. The 0.3 preview is a release candidate. Verify your own signed app and model service before deployment.

## License

The project's original code and documentation use the [MIT license](LICENSE). Preserve the applicable [third-party licenses and notices](THIRD_PARTY_NOTICES.md) when redistributing components.
