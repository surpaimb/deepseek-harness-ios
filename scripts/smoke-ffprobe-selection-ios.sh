#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -lt 2 || $# -gt 3 ]]; then
  printf 'Usage: %s <booted-simulator-UDID> <simulator-build-products> [audio-tracks.mov]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
device="$1"
products="$(cd "$2" && pwd)"
framework="${DSH_FFPROBE_SIM_FRAMEWORK:-$root/.artifacts/ffmpeg-ios/DSHFFmpeg.xcframework/ios-arm64-simulator/DSHFFmpeg.framework}"
framework="$(cd "$(dirname "$framework")" && pwd)/$(basename "$framework")"
cmp "$root/Optional/FFmpeg/Include/DSHFFmpeg.h" "$framework/Headers/DSHFFmpeg.h"
test -f "$products/DSHRuntime.o"
test -f "$products/DSHWorkspacePOSIX.o"
mkdir -p "$root/.artifacts"
out="$(mktemp -d "$root/.artifacts/ffprobe-selection.XXXXXX")"
printf 'FFprobe selection artifacts: %s\n' "$out"

if [[ $# -eq 3 ]]; then
  fixture="$(cd "$(dirname "$3")" && pwd)/$(basename "$3")"
else
  fixture="$out/audio-tracks.mov"
  ffmpeg -hide_banner -loglevel error -nostdin \
    -f lavfi -i 'color=blue:size=32x32:rate=8:duration=1' \
    -f lavfi -i 'sine=frequency=220:sample_rate=48000:duration=1' \
    -f lavfi -i 'aevalsrc=0.2*sin(2*PI*440*t)|0.2*sin(2*PI*880*t):s=48000:d=1' \
    -map 0:v -map 1:a -map 2:a -threads 1 -c:v mpeg4 -c:a pcm_s16le "$fixture"
fi
ffmpeg -hide_banner -loglevel error -nostdin -i "$fixture" \
  -map 0:v:0 -map 0:a:0 -map 0:v:0 -map 0:a:1 -c copy "$out/interleaved-tracks.mov"
cat > "$out/chapters.ffmeta" <<'EOF'
;FFMETADATA1
[CHAPTER]
TIMEBASE=1/1000
START=0
END=400
title=Opening
[CHAPTER]
TIMEBASE=1/1000
START=400
END=1000
title=第二章
EOF
ffmpeg -hide_banner -loglevel error -nostdin -i "$fixture" -f ffmetadata -i "$out/chapters.ffmeta" \
  -map 0:v:0 -map 0:a:0 -map_chapters 1 -threads 1 -c:v copy -c:a aac "$out/chapters.mp4"

module_cache="$root/.artifacts/ffprobe-swift-module-cache"
mkdir -p "$module_cache"
cat > "$module_cache/DSHWorkspacePOSIX.modulemap" <<EOF
module DSHWorkspacePOSIX {
    umbrella header "$root/Sources/DSHWorkspacePOSIX/include/DSHWorkspacePOSIX.h"
    export *
}
EOF
xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 6 -target arm64-apple-ios17.0-simulator \
  -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -I "$products" \
  -module-cache-path "$module_cache" -Xcc "-fmodule-map-file=$module_cache/DSHWorkspacePOSIX.modulemap" \
  -F "$(dirname "$framework")" "$root/Examples/FFmpegProbeSmoke/FFmpegProbeSmoke.swift" \
  "$root/Optional/FFmpeg/DSHMediaWorkspaceTool.swift" "$root/Optional/FFmpeg/DSHMediaCommand.swift" \
  "$products/DSHRuntime.o" "$products/DSHWorkspacePOSIX.o" -framework DSHFFmpeg \
  -Xlinker -rpath -Xlinker "$(dirname "$framework")" -o "$out/probe"
xcrun simctl spawn "$device" "$out/probe" "$fixture" "$out/interleaved-tracks.mov" "$out/chapters.mp4" | tee "$out/report.json"
