# Your first DSH session in Swift

[简体中文](ios-quickstart-zh.md) · [SDK overview](../README.md)

Run a new SwiftUI app twice. The first launch opens a real embedded DSH session. The second restores the same session and sends another message. A deterministic model fixture on your Mac supplies the reply. It does not call a paid service or need an account.

Use an Apple Silicon Mac, Xcode, an arm64 iPhone or iPad simulator, and a checkout of this repository containing [Examples/Quickstart](../Examples/Quickstart). The installer supports Node.js 18+. Use the project's Node.js 24.23.0 for the fixture. This guide pins SDK `0.3.0-rc.2` and its embedded DSH `0.3.0-rc.2`.

## 1. Start the local model

Clone the example source and keep the server running. If you already have a checkout, run just the last command from its root. It listens only on the Mac's loopback interface. Use the simulator for this example. A physical device has its own loopback interface.

```sh
git clone --depth 1 --branch v0.3.0-rc.2 https://github.com/surpaimb/deepseek-harness-ios.git
cd deepseek-harness-ios
node Examples/VerificationApp/mock-model.mjs
```

The server should announce port `41727`. The demo uses the fixture's built-in dummy value. Never substitute a real key in the sample source.

## 2. Install the SDK in a separate app

Create a new **iOS → App** in Xcode, choosing SwiftUI and Swift. In another terminal, change to the **new app directory**, alongside its `.xcodeproj`. Run `npm init -y` only if the project has no `package.json`.

```sh
npm install --save-exact dsh-ios-runtime@0.3.0-rc.2
./node_modules/.bin/dsh-ios-runtime prepare
test -f node_modules/dsh-ios-runtime/SDK/Package.swift
cat node_modules/dsh-ios-runtime/SDK/RuntimeManifest.json
```

The manifest should show `deepSeekHarness` as `0.3.0-rc.2` and `nodeVersion` as `24.23.0`. The explicit prepare step also works when install scripts are disabled. Commit `package.json` and `package-lock.json`. On CI, run `npm ci --ignore-scripts` followed by the same prepare step before building.

1. In Xcode, choose **File → Add Package Dependencies → Add Local**. Select **`node_modules/dsh-ios-runtime/SDK`** and add **DSHLocalRuntime** to the app target. Keep the package's own Swift language settings.
2. In the new throwaway project only, replace the generated `@main` app file with [QuickstartApp.swift](../Examples/Quickstart/QuickstartApp.swift). Add [AppACP.swift](../Examples/Quickstart/AppACP.swift) to the same target. Copy both files into the project. Leave only one `@main` entry point.
3. Pick an arm64 iPhone or iPad simulator and run. The SDK deployment target is iOS 15 or later. The demo needs neither a signed device nor the optional QuickJS product.

## 3. Check first launch and recovery

| Action | Expected result |
| --- | --- |
| Wait for the first turn to finish | `New session · end_turn` and the fixture reply `设备测试答复已完成。` |
| Stop the process in Xcode, then run again without uninstalling | `Resumed · end_turn` and a new reply from the same fixture |
| Finish testing | Stop the app and press Control-C in the fixture terminal |

The first startup may spend more than ten seconds loading the engine. Wait for `end_turn`. If model contact fails, check port 41727 and the fixture process. If a session cannot be restored, check the account scope, original session ID, and canonical workspace. Only uninstall the disposable demo if you intend to erase its history.

## 4. Use the client with your own UI

Use [AppACP.swift](../Examples/Quickstart/AppACP.swift) as a serial ACP v1 example. Keep your existing app entry point. Create one `DSHLocalRuntime` per process and use a stable opaque scope ID per account and workspace. Create the workspace first and resolve it with `realpath`. Use that path for both the scope and ACP `cwd`. Keep runtime state outside the workspace.

- Open one scope with `openACP(scope:)`. If you also need capability discovery, use `openClient(scope:)` followed by the client's `openACP()`. Only one scope can be active at a time.
- Read `connection.frames` from a single consumer. Await `initialize`, then `session/new` or `session/resume`. Save the session ID per scope. Render `agent_message_chunk` updates until the matching `session/prompt` response. Maintain UI history separately.
- This text-only demo cancels every permission request. For tools, show the operation and destination, match `toolCallId`, and return the user's actual `optionId` once with `answerPermission`. Dismissal means cancellation. On stop, send `session/cancel`, cancel pending permissions and drain the original turn.
- Load credentials in the host from protected storage and use a trusted HTTPS model service. Prompts and approved tool output can be sent to that service. Close the scope before switching accounts. Verify a signed device and live service separately.

[ACP session setup](https://agentclientprotocol.com/protocol/v1/session-setup) · [Tool calls](https://agentclientprotocol.com/protocol/v1/tool-calls) · [Third-party notices](../THIRD_PARTY_NOTICES.md)
