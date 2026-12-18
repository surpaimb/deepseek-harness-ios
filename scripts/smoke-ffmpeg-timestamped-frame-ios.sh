#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -ne 3 ]]; then
  printf 'Usage: %s <booted-simulator-UDID> <simulator-build-products> <staged-Engine>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "$0")/.." && pwd)"
device="$1"
products="$(cd "$2" && pwd)"
engine="$(cd "$3" && pwd)"
framework="${DSH_FFMPEG_TIMESTAMP_SIM_FRAMEWORK:-$root/.artifacts/ffmpeg-ios/DSHFFmpeg.xcframework/ios-arm64-simulator/DSHFFmpeg.framework}"
framework="$(cd "$(dirname "$framework")" && pwd)/$(basename "$framework")"
cmp "$root/Optional/FFmpeg/Include/DSHFFmpeg.h" "$framework/Headers/DSHFFmpeg.h"
test -f "$products/DSHRuntime.o"
test -f "$products/DSHWorkspacePOSIX.o"
test -f "$engine/main.mjs"
mkdir -p "$root/.artifacts"
out="$(mktemp -d "$root/.artifacts/ffmpeg-timestamped-frame.XXXXXX")"
printf 'FFmpeg timestamped frame artifacts: %s\n' "$out"
mkdir -p "$out/engine-workspace"

ffmpeg -hide_banner -loglevel error -nostdin \
  -f lavfi -i 'color=red:size=32x32:rate=10:duration=0.2' \
  -f lavfi -i 'color=lime:size=32x32:rate=10:duration=0.2' \
  -f lavfi -i 'color=blue:size=32x32:rate=10:duration=0.2' \
  -filter_complex '[0:v][1:v][2:v]concat=n=3:v=1:a=0[v]' -map '[v]' \
  -c:v libx264 -threads 1 -bf 2 -x264-params 'scenecut=0:b-adapt=0' -pix_fmt yuv420p \
  -video_track_timescale 90000 "$out/colors.mp4"
ffmpeg -hide_banner -loglevel error -nostdin -i "$out/colors.mp4" -output_ts_offset 2.5 \
  -c copy -video_track_timescale 90000 "$out/offset.mp4"
ffmpeg -hide_banner -loglevel error -nostdin -itsoffset 0.170 -i "$out/colors.mp4" \
  -f lavfi -i 'sine=frequency=440:sample_rate=48000:duration=1' \
  -map 0:v:0 -map 1:a:0 -c:v copy -c:a aac -video_track_timescale 90000 "$out/lead-audio.mp4"
python3 - "$out" <<'PY'
from pathlib import Path
import json
import subprocess
import sys

folder = Path(sys.argv[1])
checks = {}
for fixture, video_start, container_start in (
    ("colors.mp4", 0.0, 0.0), ("offset.mp4", 2.5, 2.5), ("lead-audio.mp4", 0.170, 0.0),
):
    probe = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0",
         "-show_entries", "stream=start_time,time_base,has_b_frames:format=start_time", "-of", "json", str(folder / fixture)],
        capture_output=True, check=True,
    )
    metadata = json.loads(probe.stdout)
    track = metadata["streams"][0]
    assert abs(float(track["start_time"]) - video_start) < 0.0001, metadata
    assert abs(float(metadata["format"]["start_time"]) - container_start) < 0.0001, metadata
    assert track["time_base"] == "1/90000" and track["has_b_frames"] > 0, track
    checks[fixture] = metadata
(folder / "fixtures.json").write_text(json.dumps(checks, indent=2) + "\n")
PY

module_cache="$root/.artifacts/ffmpeg-timestamped-frame-module-cache"
mkdir -p "$module_cache"
cat > "$out/DSHWorkspacePOSIX.modulemap" <<EOF
module DSHWorkspacePOSIX {
    umbrella header "$root/Sources/DSHWorkspacePOSIX/include/DSHWorkspacePOSIX.h"
    export *
}
EOF
xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 6 -target arm64-apple-ios17.0-simulator \
  -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -I "$products" -F "$(dirname "$framework")" \
  -module-cache-path "$module_cache" -Xcc "-fmodule-map-file=$out/DSHWorkspacePOSIX.modulemap" \
  "$root/Examples/FFmpegTimestampedFrameSmoke/FFmpegTimestampedFrameSmoke.swift" \
  "$root/Optional/FFmpeg/DSHMediaWorkspaceTool.swift" "$root/Optional/FFmpeg/DSHMediaCommand.swift" \
  "$products/DSHRuntime.o" "$products/DSHWorkspacePOSIX.o" -framework DSHFFmpeg \
  -Xlinker -rpath -Xlinker "$(dirname "$framework")" -o "$out/probe"

engine_pid=''
model_pid=''
cleanup() {
  for pid in "$model_pid" "$engine_pid"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  done
}
trap cleanup EXIT
token="$(openssl rand -hex 32)"
node "$engine/main.mjs" "$out/engine-ready.json" "$token" "$out/engine-data" > "$out/engine.log" 2>&1 &
engine_pid=$!
node "$root/Examples/FFmpegSmoke/model-fixture.mjs" "$out/model-port" > "$out/model.log" 2>&1 &
model_pid=$!
for attempt in {1..20}; do
  [[ -s "$out/engine-ready.json" && -s "$out/model-port" ]] && break
  kill -0 "$model_pid" "$engine_pid"
  sleep 1
done
engine_port="$(plutil -extract port raw -o - "$out/engine-ready.json")"
SIMCTL_CHILD_DSH_TIMED_FRAME_ENGINE_PORT="$engine_port" SIMCTL_CHILD_DSH_TIMED_FRAME_ENGINE_TOKEN="$token" \
  SIMCTL_CHILD_DSH_TIMED_FRAME_MODEL_PORT="$(cat "$out/model-port")" SIMCTL_CHILD_DSH_TIMED_FRAME_ENGINE_WORKSPACE="$out/engine-workspace" \
  xcrun simctl spawn "$device" "$out/probe" "$out" | tee "$out/report.json"
