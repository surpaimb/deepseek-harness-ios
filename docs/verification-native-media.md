# CPython and FFmpeg in VerificationApp

The full VerificationApp embeds the official Python.org CPython 3.15.2 iOS XCFramework and FFmpeg 9.1. The `project.native-media.yml` fragment adds those frameworks, the locked Python resources, and the app's workspace tool adapters. The lean XcodeGen spec and Swift package build independently. [CPython sources and licenses](cpython-ios-proof.md) · [FFmpeg guide](ffmpeg-ios.md)

## Prepare and run

```sh
scripts/prepare-example-ios.sh
open Examples/VerificationApp/DSHVerification.xcodeproj
```

For an offline preparation with the pinned downloads and packed dependencies already cached:

```sh
DSH_CPYTHON_OFFLINE=1 DSH_PYTHON_PACKAGES_OFFLINE=1 DSH_WORKSPACE_PYTHON_OFFLINE=1 DSH_FFMPEG_OFFLINE=1 \
  scripts/stage-verification-native-media-ios.sh
```

The preparer stages native CPython, locked offline pip resources and the separate WebAssembly workspace interpreter together under `.artifacts/verification-native-media`. Set `DSH_CPYTHON_VERSION=3.14.10` to build with the reviewed BeeWare fallback. The preparer reuses `.artifacts/ffmpeg-ios/DSHFFmpeg.xcframework` when both slices and their public headers match. On a new checkout, the FFmpeg build script prepares the pinned source and both slices. The full app includes the interpreter and media-library notices. The Python resource stage verifies the wheel locks before installation.

To build the full app with the FFmpeg 9.0.2 release used by Fish Pocket, select its project explicitly:

```sh
scripts/prepare-example-ios.sh --ffmpeg-9.0.2
open Examples/VerificationApp/DSHVerificationFFmpeg902.xcodeproj
```

This project uses the normal `DSHVerification` scheme and selects the arm64 XCFramework from `.artifacts/ffmpeg-ios-9.0.2`. Both slices must match the reviewed header and carry the selected version's source notice before the preparer reuses them. `DSH_FFMPEG_OFFLINE=1` allows preparation with the cached pinned archive. The standard full and device-core projects select FFmpeg 9.1. [Fish Pocket component pins](https://github.com/imsai-sh/fish-pocket/blob/c93916505efea46cbdc42fb6a85acab30a2141f9/THIRD_PARTY_NOTICES.md#主要组件)

## Workspace tools

Open **本机工具文件** and choose a UTF-8 text, JSON, audio, or video file from Files. The host stores the selected bytes at a unique workspace path. Copy that relative path from the row menu and provide it with the request. The existing DSH approval sheet applies to each invocation. The grant applies to this workspace for this app launch. Revoke tool access from the file row. The imported workspace copy remains available in the workspace. If the file is replaced or its contents change, select it again to grant access to the new bytes.

- `host_workspace_python` summarizes text (`textStats`) or JSON (`jsonSummary`). It accepts up to 32 KiB and returns counts or JSON shape. The interpreter runs one bundled analysis module with `wcwidth` 0.2.14. The package screen also offers offline pip installation of the preapproved wheels for this account and workspace. [Offline pip interface](cpython-ios-proof.md#在-ios-内离线安装)
- `host_workspace_media` accepts up to 32 MiB of input in the bounded formats listed in the [FFmpeg guide](ffmpeg-ios.md). It probes tracks, extracts a first frame or mono PCM WAV, and writes short MP4 exports to `media-results/`. Supported MP4 audio modes are `videoOnly`, `copyAAC`, and `encodeAAC`. H.264 and HEVC availability depends on VideoToolbox. The tool uses the typed libav adapter, custom in-memory I/O, and bounded output.

## Regression smoke

```sh
DSH_CPYTHON_VERSION=3.15.2 scripts/smoke-verification-native-media-ios.sh <bootable-iOS-simulator-UDID>
```

The Debug smoke uses a loopback model, a synthetic WAV, and synthetic text. It exercises the normal host tool registration and approval protocol in one embedded DSH scope. The model verifies the exact CPython version during approved text and JSON analysis. The smoke also verifies FFmpeg output and blocks access after replacement or revocation. Results and build logs are saved under `.artifacts/verification-native-media-<run-id>/`. When given a project, the script uses a distinct bundle identifier and removes the test app on exit.

For the FFmpeg 9.0.2 project, pass a built simulator App of that profile to the smoke runner. Use a dedicated simulator because this invokes the App with its existing bundle identifier.

```sh
DSH_FFMPEG_VERSION=9.0.2 DSH_CPYTHON_VERSION=3.15.2 \
  scripts/smoke-verification-native-media-ios.sh <simulator-UDID> <path-to-DSHVerification.app>
```

When an expected FFmpeg version is provided, the runner checks the embedded source notice and asks the host to approve `ffprobe -version`. The local model checks the version returned by the linked library. The report records that result alongside the approved WAV probe and the rejected FFmpeg invocation.

The FFmpeg 9.0.2 full app passed all ten checks on the arm64 iPad Pro simulator. The build embeds the Mini App widget and Share Inbox extensions. The test used a separate simulator bundle identity and removed it afterward. A preflight with FFmpeg 9.1 as the expected version rejected the 9.0.2 bundle.

The full opt-in project also built for unsigned arm64 iPhoneOS. Its app contains the FFmpeg 9.0.2 device framework and both extensions. Installation and runtime behavior on a physical device still need verification.

The public `--ffmpeg-9.0.2` preparation command completed in an isolated source snapshot using offline caches. It staged the Engine and generated `DSHVerificationFFmpeg902.xcodeproj` with the 9.0.2 reference and the pinned Swift package resolution.
