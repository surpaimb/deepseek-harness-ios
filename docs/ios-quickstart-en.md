# Embed DeepSeek Harness in an iOS app

`dsh-ios-runtime@0.2.0` packages the DSH engine, a Swift interface and NodeMobile for iOS. DSH runs inside your app and handles sessions, workspace tools and Agent Client Protocol (ACP) messages. Your app supplies its own UI, account scope, approval controls and model configuration. Model inference runs on the service you configure. [npm version page](https://www.npmjs.com/package/dsh-ios-runtime/v/0.2.0) · [DeepSeek Harness upstream](https://github.com/deepseek-ai/deepseek-harness)

## 1. Install and link the SDK

Run the following in your host project on a Mac with Xcode. Create a `package.json` with `npm init -y` first if your Swift project has no npm manifest.

```sh
npm install --save-exact dsh-ios-runtime@0.2.0
test -f node_modules/dsh-ios-runtime/SDK/Package.swift
```

In Xcode, choose **File → Add Package Dependencies → Add Local**, select `node_modules/dsh-ios-runtime/SDK`, and add the `DSHLocalRuntime` product to your app target. The package's deployment target is iOS 15. It contains arm64 slices for devices and Apple Silicon simulators. [Apple's local Swift package instructions](https://developer.apple.com/documentation/xcode/editing-a-package-dependency-as-a-local-package)

Commit both npm manifests. On CI with lifecycle scripts disabled, run `npm ci --ignore-scripts` and then `./node_modules/.bin/dsh-ios-runtime prepare` on the Mac before building with Xcode. The npm installer requires Node.js 18 or later. The embedded Node runtime is already included for iOS.

## 2. Start the runtime and open ACP

Keep one `DSHLocalRuntime` for your app process. Create separate app-private directories for runtime data and for the workspace. Use a stable account scope ID and load model credentials from your host's credential store.

On iOS, resolve the workspace with `realpath` after creating it. Pass the canonical URL to the runtime scope and use the same canonical path as the ACP session `cwd`. An iOS sandbox directory may be presented under the `/var` alias.

Within a main-actor owner that retains the runtime, open the connection and send the ACP handshake. The code assumes your app has already supplied the private storage directory, account ID, resolved workspace and model configuration.

```swift
import DSHLocalRuntime

let runtime = DSHLocalRuntime(dataDirectory: privateRuntimeDirectory)
let connection = try await runtime.openACP(scope: DSHRuntimeScope(
    id: accountScopeID,
    workspace: canonicalWorkspaceURL,
    model: configuredModel
))

try await connection.send(.object([
    "jsonrpc": .string("2.0"),
    "id": .integer(1),
    "method": .string("initialize"),
    "params": .object(["protocolVersion": .integer(1), "clientCapabilities": .object([:])])
]))
```

Use one reader for `connection.frames`. Match the handshake result by ID, then send `session/new` and `session/prompt`. Display assistant updates from `session/update` as they arrive. Present `session/request_permission` in your app and reply with the user's selected option. [ACP prompt turns](https://agentclientprotocol.com/protocol/v1/prompt-turn) · [ACP tool calls](https://agentclientprotocol.com/protocol/v1/tool-calls)

## 3. Verify that the conversation survives a restart

Create a harmless text file in the authorized workspace. Ask the model to read it and check that your app presents the permission request before the tool result arrives. Allow the operation once and verify the reply. Terminate the app, reopen ACP, restore the original session using `session/resume`, and send a follow-up. Retain the session ID and any transcript data your UI needs inside the same account scope. Call `runtime.close()` before switching accounts. [ACP session setup](https://agentclientprotocol.com/protocol/v1/session-setup)

This flow was tested with the public `0.1.0` package from an independent Swift host on an iPhone simulator and on an 签名 iPhone connected to a real model service.

SDK `0.2.0` bundles DeepSeek Harness `0.2.2-rc.5`. The archive includes the project's MIT license and third-party notices. [License and distribution details](runtime-distribution-ios.md#商用与分发许可)
