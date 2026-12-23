# dsh-ios-runtime

**Run DeepSeek Harness inside an iPhone or iPad app.** Use Swift to stream replies, ask permission before a tool reads a file, and resume the conversation after relaunch.

[简体中文](README.zh-CN.md) · [Install](#install) · [FinClaw demo](#finclaw-tool-approvals) · [npm](https://www.npmjs.com/package/dsh-ios-runtime) · [Issues](https://github.com/surpaimb/deepseek-harness-ios/issues) · [Third-party notices](THIRD_PARTY_NOTICES.md)

This independent SDK embeds [DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) and NodeMobile in your app process. Your app supplies its UI, accounts, approvals and model configuration. Inference runs on the configured service. Prompts and approved tool results can reach that service. Local sessions work without a desktop DSH host.

## Choose a version

| SDK release | npm tag | Embedded DSH | Start here |
| --- | --- | --- | --- |
| [0.2.0 · Stable](https://github.com/surpaimb/deepseek-harness-ios/releases/tag/v0.2.0) | `latest` | `0.2.2-rc.5` | [Integrate ACP into your app](https://github.com/surpaimb/deepseek-harness-ios/blob/v0.2.0/docs/ios-quickstart-en.md) |
| [0.3.0-rc.2 · Release candidate](https://github.com/surpaimb/deepseek-harness-ios/releases/tag/v0.3.0-rc.2) | `next` | `0.3.0-rc.2` | [Run the SwiftUI simulator example](https://github.com/surpaimb/deepseek-harness-ios/blob/v0.3.0-rc.2/docs/ios-quickstart-en.md) |

Both versions support ACP streaming, tool approvals and session recovery through `DSHLocalRuntime.openACP(scope:)`. Choose **0.2.0** for the stable Swift interface. Try **0.3.0-rc.2** for `openClient(scope:)`, on-demand MCP tool loading and the optional `DSHQuickJSPTC` product. The examples on `main` target the candidate.

**Build paths.** The original 0.2.0 npm package includes build-machine paths in both NodeMobile slices. The 0.3 candidate rebuilds both slices to remove them. If you redistribute 0.2.0, review the [isolated build instructions](https://github.com/surpaimb/deepseek-harness-ios/blob/v0.2.0/docs/node-ios.md#隔离构建) first.

## Install

On a Mac with Xcode and Node.js 18+, open your **app project**. Run `npm init -y` if it has no `package.json`. Choose **one** of the following commands to pin the SDK.

**Stable**

```sh
npm install --save-exact dsh-ios-runtime@0.2.0
```

**Release candidate**

```sh
npm install --save-exact dsh-ios-runtime@0.3.0-rc.2
```

For either version, prepare the SDK before opening Xcode. This also works when npm install scripts are disabled.

```sh
./node_modules/.bin/dsh-ios-runtime prepare
test -f node_modules/dsh-ios-runtime/SDK/Package.swift
```

1. In Xcode, choose **File → Add Package Dependencies → Add Local**. Select `node_modules/dsh-ios-runtime/SDK` and link **DSHLocalRuntime** to your app target.
2. Check `deepSeekHarness` in `node_modules/dsh-ios-runtime/SDK/RuntimeManifest.json` against the table above. Both versions bundle NodeMobile `24.23.0` for arm64 devices and Apple Silicon simulators, targeting iOS/iPadOS 15+.
3. Commit `package.json` and `package-lock.json`. On CI, run `npm ci` followed by the same prepare step. Rebuild the app after changing versions.

The root Swift package is for source development. Use the local package installed by npm to link the prebuilt engine.

## FinClaw tool approvals

**Episode 2 · Can the agent read a file twice if you tap “Allow once”?** A test build of FinClaw for iOS uses **0.3.0-rc.2** to analyze a fictional earnings report. When the agent calls `read_workspace_text`, the app shows the file and asks for approval through ACP `session/request_permission`. FinClaw is an example app. The SDK has no dependency on it.

https://github.com/user-attachments/assets/493b82c3-6e61-4e52-83dd-c22800fd11b9

The video compares two runs. Denying the read returns no new data. Allowing it once returns revenue and net income for two periods. Revenue rose 20%, yet net income fell 10%. Net margin dropped from **10% to 7.5%**.

In a separate test, we requested the same file three times in one session. We denied the first read and allowed the second once. **The app asked again on the third read.** We denied it. The three calls returned **0, 4 and 0** new fields, respectively. Earlier results stayed in the conversation history.

[Watch the MP4](https://github.com/user-attachments/assets/493b82c3-6e61-4e52-83dd-c22800fd11b9) · 25 seconds · iPhone Simulator · Chinese captions and AI narration · Shortened waits. A script drove the UI and calculated the metrics. A model running on a Mac summarized the trend.

## Resume a conversation after relaunch

**Episode 1** uses **0.3.0-rc.2** on the iPhone simulator. The app and the mock model service both restart. The follow-up question omits the meeting place. The mock service reads it from the session history in the new request. Look for the same session fingerprint, `875B4117`, on both launches.

https://github.com/user-attachments/assets/622e0a6f-2bf6-4163-a348-0c0aa252bb48

[Download the MP4](https://github.com/surpaimb/deepseek-harness-ios/releases/download/v0.3.0-rc.2/dsh-ios-demo.mp4) · 26 seconds · Chinese captions · Mock model · Startup waits shown at 10× speed

The recording uses a separate Swift demo app. To test recovery without an API key, run the [SwiftUI quickstart](https://github.com/surpaimb/deepseek-harness-ios/blob/v0.3.0-rc.2/docs/ios-quickstart-en.md) twice. It uses a simpler UI and a fixed reply.

## What the app controls

| Task | SDK entry point | Host responsibility |
| --- | --- | --- |
| Stream a conversation | `openACP(scope:)`, `session/update` | Render text, store the scoped session ID and restore UI history |
| Approve a tool | `session/request_permission` | Show the operation and target, return the user's choice once |
| Discover MCP tools on demand (0.3) | `openClient(scope:)`, `featureSupport()` | Review endpoints, grant access and handle revocation |
| Run a read-only program (0.3) | Optional `DSHQuickJSPTC` | Select a preset, approve individual calls and reset session state |

iOS limits background execution, processes and cross-app access. Desktop helpers require a separate service. Some features need additional app permissions or credentials. Check support at runtime. Simulator tests and signed-device results are tracked separately.

## 0.3 examples and verification

- [Swift client](Examples/Quickstart/AppACP.swift) · [App example](Examples/Quickstart/QuickstartApp.swift) · [ACP protocol](https://agentclientprotocol.com/protocol/v1/overview)
- [0.3 capability matrix](docs/dsh-0.3-ios-capabilities.md) · [Test records](docs/dsh-0.3-ios-verification.md) · [Build from source](docs/developing-ios.md) (Chinese)
- [SDK packaging](docs/runtime-distribution-ios.md) · [Pinned upstream inputs](engine/upstream-lock.json) · [Engine lockfile](engine/package-lock.json)

[Release notes](CHANGELOG.md) · [Build a local archive](docs/node-ios.md#隔离构建). Test your signed app and model service before deployment.

## License

The project's original code and documentation use the [MIT license](LICENSE). Preserve the applicable [third-party licenses and notices](THIRD_PARTY_NOTICES.md) when redistributing components.
