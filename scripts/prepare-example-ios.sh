#!/usr/bin/env bash
set -euo pipefail

runtime_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
example="$runtime_root/Examples/VerificationApp"
artifact_store="$runtime_root/.artifacts"
spec="$example/project.full.yml"
project=DSHVerification
native_tools=1
ffmpeg_version=9.1
node_release_dir=""
engine_directory="$example/Engine"
media_directory=verification-native-media
python_version="${DSH_CPYTHON_VERSION:-3.15.2}"
usage() {
  printf 'Usage: %s [--lean|--device-core|--ffmpeg-9.0.2|--fish-pocket-reference]\n' "$0" >&2
}

if [[ $# -gt 1 ]]; then
  usage
  exit 2
fi

case "${1:-}" in
    '') ;;
    --lean) spec="$example/project.yml"; native_tools=0 ;;
    --device-core) spec="$example/project.device-core.yml"; project=DSHVerificationDeviceCore ;;
    --ffmpeg-9.0.2)
      spec="$example/project.full-ffmpeg-902.yml"
      project=DSHVerificationFFmpeg902
      ffmpeg_version=9.0.2
      ;;
    --fish-pocket-reference)
      spec="$example/project.full-fish-pocket-reference.yml"
      project=DSHVerificationFishPocketReference
      ffmpeg_version=9.0.2
      python_version=3.15.2
      media_directory=verification-fish-pocket-native-media
      node_release_dir="$artifact_store/node-mobile-24.20.0-0"
      engine_directory="$artifact_store/verification-fish-pocket-config/Engine"
      ;;
    *) usage; exit 2 ;;
esac

if [[ "$(uname -s)" != Darwin ]]; then
  printf '%s\n' 'The example Xcode project can only be prepared on macOS.' >&2
  exit 1
fi
xcodegen --version
if [[ -n "$node_release_dir" ]]; then
  if [[ ! -d "$node_release_dir" ]]; then
    release_inputs=()
    if [[ -n "${DSH_DIGIDEM_NODE_ARCHIVE:-}" ]]; then
      release_inputs+=(--archive "$DSH_DIGIDEM_NODE_ARCHIVE")
    fi
    if [[ -n "${DSH_DIGIDEM_NODE_LICENSE:-}" ]]; then
      release_inputs+=(--license "$DSH_DIGIDEM_NODE_LICENSE")
    fi
    python3 "$runtime_root/scripts/stage-digidem-node-ios.py" 24.20.0-0 "$node_release_dir" \
      "${release_inputs[@]:+"${release_inputs[@]}"}"
  fi
elif [[ ! -d "$runtime_root/Vendor/NodeMobile.xcframework" ]]; then
  printf '%s\n' 'Build the pinned XCFramework first with scripts/build-node-ios.sh.' >&2
  exit 1
fi

if [[ "$native_tools" -eq 1 ]]; then
  export DSH_INCLUDE_OFFLINE_PNPM="${DSH_INCLUDE_OFFLINE_PNPM:-1}"
  export DSH_INCLUDE_OFFLINE_PIP="${DSH_INCLUDE_OFFLINE_PIP:-1}"
  export DSH_INCLUDE_OFFICIAL_CLI="${DSH_INCLUDE_OFFICIAL_CLI:-1}"
  export DSH_INCLUDE_DS_BOT_ROUTING="${DSH_INCLUDE_DS_BOT_ROUTING:-1}"
  export DSH_INCLUDE_REVIEWED_PLUGINS="${DSH_INCLUDE_REVIEWED_PLUGINS:-1}"
  export DSH_INCLUDE_BUNDLED_MCP_STDIO="${DSH_INCLUDE_BUNDLED_MCP_STDIO:-1}"
  bash "$runtime_root/scripts/prepare-swiftterm-ios.sh"
  bash "$runtime_root/scripts/stage-verification-mini-app-react-ios.sh"
  bash "$runtime_root/scripts/stage-quickjs-ios.sh" "$artifact_store/verification-quickjs"
  swiftterm="$runtime_root/Optional/SwiftTermTerminal/Vendor/SwiftTerm"
  notices="$runtime_root/Vendor/VerificationPresentationNotices"
  mkdir -p "$notices"
  cp "$swiftterm/LICENSE" "$notices/SwiftTerm-LICENSE.txt"
  cp "$swiftterm/SourceRevision.txt" "$notices/SwiftTerm-SourceRevision.txt"
  if [[ ! -f "$artifact_store/aec3-ios/DSHAEC3.xcframework/Info.plist" ]]; then
    bash "$runtime_root/scripts/build-aec3-ios.sh"
  fi
  DSH_FFMPEG_VERSION="$ffmpeg_version" DSH_CPYTHON_VERSION="$python_version" \
    DSH_VERIFICATION_NATIVE_MEDIA_DIRECTORY="$media_directory" bash "$runtime_root/scripts/stage-verification-native-media-ios.sh"
  native_git="$artifact_store/libgit2-ios/DSHLibGit2.xcframework"
  git_bridge="$runtime_root/Optional/LibGit2/DSHRemoteGitBridge.h"
  if [[ ! -f "$native_git/Info.plist" ||
        ! -s "$native_git/ios-arm64/Headers/libgit2-llhttp-LICENSE-MIT.txt" ||
        ! -s "$native_git/ios-arm64-simulator/Headers/libgit2-llhttp-LICENSE-MIT.txt" ]] ||
      ! cmp -s "$git_bridge" "$native_git/ios-arm64/Headers/DSHRemoteGitBridge.h" ||
      ! cmp -s "$git_bridge" "$native_git/ios-arm64-simulator/Headers/DSHRemoteGitBridge.h"; then
    bash "$runtime_root/scripts/build-libgit2-ios.sh"
  fi
fi

mkdir -p "$artifact_store" "$(dirname "$engine_directory")"
build_dir="$(mktemp -d "$artifact_store/example-engine.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT
DSH_IOS_NODE_RELEASE_DIR="$node_release_dir" bash "$runtime_root/scripts/stage-ios-engine.sh" "$build_dir/Engine"
rm -rf "$engine_directory"
mv "$build_dir/Engine" "$engine_directory"
xcodegen generate --spec "$spec" --project "$example"
if [[ "$native_tools" -eq 1 ]]; then
  resolution="$example/$project.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
  mkdir -p "$resolution"
  cp "$runtime_root/Optional/NativeMath/Package.resolved" "$resolution/Package.resolved"
fi
