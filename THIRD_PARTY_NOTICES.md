# Third-party components and notices

The MIT license in the project root covers original work by this project. Retain each component's own copyright, license, attribution and applicable source notices. This index describes the default iOS SDK and separately built examples. Paths starting with `Engine/` are relative to `SDK/Sources/DSHLocalRuntime/`.

## Default SDK and engine

| Component | Source and terms | Location in the distribution |
| --- | --- | --- |
| DeepSeek Harness 0.3.0-rc.2 | [Pinned upstream](https://github.com/deepseek-ai/deepseek-harness/tree/3c8592f5417a5cb74e52832ac656260f3a3b58ee), MIT | `Engine/Licenses/DeepSeek-Harness.txt`, individual package notices and `Engine/upstream-lock.json` |
| NodeMobile 24.23.0 | [Node.js](https://github.com/nodejs/node/blob/v24.23.0/LICENSE), [mobile build recipe](https://github.com/digidem/nodejs-mobile/tree/5225fdc462fbe14abba6b6dcfbd3399086297c8b), MIT and bundled notices, Abseil under Apache-2.0 | `Engine/Licenses/NodeMobile-LICENSE.txt` and `NodeMobile-Abseil.txt` |
| JavaScript runtime dependencies | `Engine/package-lock.json` records package versions, declared licenses and integrity values. Check the installed tree for the chosen build. | Preserve `Engine/node_modules` including nested license files, notices, README files and source headers. |
| Bundled stdio MCP | The published candidate enables the worker transport. @modelcontextprotocol/server and core 2.2.0 and zod 4.6.7 declare MIT. | Each of these three package directories under `Engine/MCPStdio/node_modules/` contains its own LICENSE. |
| just-bash 3.6.2 | [just-bash](https://www.npmjs.com/package/just-bash/v/3.6.2), Apache-2.0, includes [CPython 3.13.2](https://github.com/python/cpython/blob/v3.13.2/LICENSE) WebAssembly | Package license and `Engine/Licenses/CPython-Wasm-3.13.2.txt` |
| QuickJS 2026-06-04 | [QuickJS](https://bellard.org/quickjs/), MIT | `SDK/Sources/DSHQuickJSPTC/QuickJSLicenses/QuickJS.txt` for the optional Swift product |
| Browser resources | ai-motion 0.4.8, page-agent-ui and @page-agent/page-controller 1.12.4, Browser Use DOM code, MIT | `SDK/Runtime/Sources/DSHRuntime/Resources/BrowserEffects` and `PageController` include provenance and licenses |
| Optional Swift resources | [KaTeX 0.18.7](https://github.com/KaTeX/KaTeX), MIT, and [Simple Icons 16.37.0](https://github.com/simple-icons/simple-icons), CC0. Brand rules remain applicable. | See `DSHMath/Resources/katex/LICENSE` and `DSHConnectorIcons/Resources/Notices` in the Swift source tree. |

## Packages without a top-level license file

The published `0.3.0-rc.1` contains 319 installed package locations in the main npm tree plus three in the separate MCP worker tree. The 13 below need additional context. **SDK 0.3.0-rc.2 includes the supplemental files.** They are under `docs/licenses/engine/` in source and `Engine/Licenses/engine/` in the rebuilt SDK. They do not retroactively change that published archive.

| Package and version | License evidence |
| --- | --- |
| @earendil-works/pi-ai, pi-schema, pi-telemetry 1.9.0 | [Upstream MIT license](https://github.com/earendil-works/pi/blob/1a6ac0bd5f435e21e35f1f9314ac24765664820d/LICENSE) in `pi-1.9.0-MIT.txt`. Preserve pi-schema's TypeBox notices too. |
| @nodable/entities 3.1.0 | [Upstream MIT license](https://github.com/nodable/val-parsers/blob/ac48e7ea591da372be023a481875c747535812b3/LICENSE) in `nodable-entities-3.1.0-MIT.txt` |
| @tokenizer/token 0.3.0 and data-uri-to-buffer 4.0.1 | MIT text in the respective package README files |
| diff3 0.0.3 | MIT notices in both `diff3.js` and `onp.js` |
| @aws-sdk/credential-provider-http 3.972.91, @aws-sdk/credential-provider-login 3.972.96, @aws-sdk/nested-clients 3.998.7 and clean-git-ref 2.0.1 | Manifests declare [Apache-2.0](https://www.apache.org/licenses/LICENSE-2.0). `Apache-2.0.txt` is the full text from @aws-sdk/core 3.981.4. Preserve upstream notices if supplied. |
| [minimisted 2.0.1](https://registry.npmjs.org/minimisted/2.0.1) | MIT, author Yoshiya Hinosawa. All seven files match the [source at npm gitHead](https://github.com/kt3k/minimisted/tree/95fdfb8d6efb9546c1117854fe3a58105f6332ce). The README declares MIT. |
| [proxy-agent-negotiate 1.1.0](https://registry.npmjs.org/proxy-agent-negotiate/1.1.0) | MIT, author Nathan Rajlich. The [npm provenance](https://registry.npmjs.org/-/npm/v1/attestations/proxy-agent-negotiate@1.1.0) identifies the [source package](https://github.com/TooTallNate/proxy-agents/tree/b7e5f7ccce1a3ac5b339cc4c587974e8989cbc16/packages/negotiate). See [upstream issue 479](https://github.com/TooTallNate/proxy-agents/issues/479). |

`Engine/Licenses/engine/MIT-terms.txt` includes the MIT terms and both author credits. We checked the archives against the engine lock, then reviewed the release sources. Neither package supplies a separate copyright line. The copyright holders and years remain unconfirmed. Do not substitute notices from sibling packages. Recheck upstream before distribution.

## Separate source builds

The default SDK does not embed the optional native FFmpeg, libgit2 or CPython builds. For products adding them, review the exact configuration and provide the applicable notices, corresponding source, changes and relinking materials where required.

- `Examples/CompanionAdapters` has a separate lockfile. The Claude Agent SDK and its platform packages point to their README or LICENSE.md for terms. They are not shipped in the iOS SDK. Review the exact package terms before distributing any companion service.
- [FFmpeg licensing](https://ffmpeg.org/legal.html) covers the LGPL configuration. See `docs/ffmpeg-ios.md` for build flags and corresponding source.
- [libgit2 COPYING](https://github.com/libgit2/libgit2/blob/49e408b3208bc3093757a1c2db938d3590f3f412/COPYING) includes a linking exception. Preserve the patch and llhttp notices described in `docs/native-git-ios.md`.
- Native CPython, AEC3, SwiftTerm, SwiftMath, bundled fonts, plugin catalogs and reviewed plugins have additional inputs. Follow their build-specific notices and check assets separately. Third-party artwork, brand names and model access are outside this project's MIT grant.
- [Fish Pocket](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/LICENSE) is a feature reference with additional terms. Its code and artwork are not an input to the SDK build. The matching KaTeX assets come from the pinned npm package via `scripts/stage-katex-assets.py`.
