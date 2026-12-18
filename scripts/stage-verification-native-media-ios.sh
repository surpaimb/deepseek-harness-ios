#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
store="$root/.artifacts"
media_directory="${DSH_VERIFICATION_NATIVE_MEDIA_DIRECTORY:-verification-native-media}"
case "$media_directory" in
  verification-native-media|verification-fish-pocket-native-media) ;;
  *) printf 'Unknown VerificationApp native media configuration: %s\n' "$media_directory" >&2; exit 2 ;;
esac
destination="$store/$media_directory"
ffmpeg_version="${DSH_FFMPEG_VERSION:-9.1}"
case "$ffmpeg_version" in
  9.1) ffmpeg_work="$store/ffmpeg-ios" ;;
  9.0.2) ffmpeg_work="$store/ffmpeg-ios-9.0.2" ;;
  *) printf 'Unsupported FFmpeg version: %s\n' "$ffmpeg_version" >&2; exit 2 ;;
esac
ffmpeg="$ffmpeg_work/DSHFFmpeg.xcframework"
mkdir -p "$store"

ffmpeg_ready() {
  local slice name=DSHFFmpeg
  for slice in ios-arm64 ios-arm64-simulator; do
    local framework="$ffmpeg/$slice/$name.framework"
    [[ -f "$framework/$name" && -f "$framework/Licenses/COPYING.LGPLv2.1" ]] || return 1
    [[ -f "$framework/Licenses/SourceVersion.txt" ]] || return 1
    [[ "$(head -n 1 "$framework/Licenses/SourceVersion.txt")" == "FFmpeg $ffmpeg_version" ]] || return 1
    [[ "$(plutil -extract CFBundleShortVersionString raw -o - "$framework/Info.plist" 2>/dev/null)" == "$ffmpeg_version" ]] || return 1
    cmp -s "$root/Optional/FFmpeg/Include/$name.h" "$framework/Headers/$name.h" || return 1
  done
}

if ! ffmpeg_ready; then
  if [[ "${DSH_FFMPEG_OFFLINE:-0}" == 1 && ! -f "$ffmpeg_work/ffmpeg-$ffmpeg_version.tar.xz" ]]; then
    printf 'Missing local FFmpeg %s framework and pinned source archive.\n' "$ffmpeg_version" >&2
    exit 1
  fi
  DSH_FFMPEG_VERSION="$ffmpeg_version" "$root/scripts/build-ffmpeg-ios.sh" "$ffmpeg_work"
  ffmpeg_ready
fi

lock="$store/.$media_directory-lock"
if ! mkdir "$lock"; then
  printf 'The VerificationApp native media resources are being staged elsewhere.\n' >&2
  exit 1
fi
stage=""
cleanup() {
  [[ -z "$stage" ]] || rm -rf "$stage"
  rmdir "$lock"
}
trap cleanup EXIT

stage="$(mktemp -d "$store/$media_directory.XXXXXX")"
DSH_CPYTHON_VERSION="${DSH_CPYTHON_VERSION:-3.15.2}" DSH_INCLUDE_OFFLINE_PIP="${DSH_INCLUDE_OFFLINE_PIP:-1}" \
  "$root/scripts/stage-cpython-ios.sh" "$stage" \
  "$root/Examples/VerificationApp/NativeMedia/dsh_workspace_text.py"
"$root/scripts/stage-workspace-python-ios.sh" "$stage/WorkspacePython"
touch "$stage/OfflinePipInputs.xcfilelist" "$stage/OfflinePipOutputs.xcfilelist"
if [[ -f "$stage/PythonResources/OfflinePip/Lock.json" ]]; then
  printf '%s\n' '$(TARGET_BUILD_DIR)/$(WRAPPER_NAME)/PythonResources/OfflinePip/Lock.json' >> "$stage/OfflinePipInputs.xcfilelist"
fi

if [[ -d "$destination" ]]; then mv "$destination" "$stage/previous"; fi
if ! mv "$stage" "$destination"; then
  if [[ -d "$stage/previous" ]]; then mv "$stage/previous" "$destination"; fi
  exit 1
fi
stage=""
if [[ -d "$destination/previous" ]]; then rm -rf "$destination/previous"; fi
printf 'VerificationApp native media staged in %s\n' "$destination"
