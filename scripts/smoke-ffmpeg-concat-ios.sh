#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# != 3 ]]; then
  printf 'Usage: %s <booted-simulator-UDID> <verified-simulator.app> <simulator-build-products>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
base="$(cd "$2" && pwd)"
products="$(cd "$3" && pwd)"
adapter="${DSH_FFMPEG_CONCAT_ADAPTER_ROOT:-$root/Optional/FFmpeg}"
framework="${DSH_FFMPEG_CONCAT_SIM_FRAMEWORK:-$root/.artifacts/ffmpeg-ios/DSHFFmpeg.xcframework/ios-arm64-simulator/DSHFFmpeg.framework}"
test -f "$base/Engine/main.mjs"
test -f "$products/DSHRuntime.o"
test -f "$products/DSHWorkspacePOSIX.o"
cmp "$adapter/Include/DSHFFmpeg.h" "$framework/Headers/DSHFFmpeg.h"
if ! xcrun simctl list devices booted -j | python3 -c 'import json,sys
assert any(d["udid"] == sys.argv[1] for devices in json.load(sys.stdin)["devices"].values() for d in devices)' "$device"; then
  printf 'Choose an already booted simulator.\n' >&2
  exit 2
fi

mkdir -p "$root/.artifacts"
out="$(mktemp -d "$root/.artifacts/ffmpeg-concat-smoke.XXXXXX")"
name=DSHFFmpegConcatSmoke
bundle="dev.dshruntime.ffmpeg-concat-smoke.$(uuidgen | tr '[:upper:]' '[:lower:]')"
app="$out/$name.app"
fixtures="$app/MediaFixtures"
mkdir -p "$app/Frameworks" "$fixtures" "$out/engine-workspace"
printf 'FFmpeg concat artifacts: %s\n' "$out"

clip() {
  local file="$1" color="$2" size="$3" time="$4" frequency="$5"
  ffmpeg -hide_banner -loglevel error -nostdin \
    -f lavfi -i "color=$color:size=$size:rate=25:duration=$time" \
    -f lavfi -i "sine=frequency=$frequency:sample_rate=48000:duration=$time" \
    -threads 1 -c:v libx264 -bf 0 -g 25 -pix_fmt yuv420p -video_track_timescale 25000 \
    -c:a aac -movflags +faststart "$fixtures/$file"
}
clip 'red clip.mp4' red 96x64 0.64 440
clip 'blue clip.mp4' blue 96x64 0.96 660
clip wrong-size.mp4 blue 112x64 0.96 660
clip partial-audio.mp4 blue 96x64 0.68 660
ffmpeg -hide_banner -loglevel error -nostdin -i "$fixtures/blue clip.mp4" -an -c copy \
  -video_track_timescale 25000 "$fixtures/no-audio.mp4"
for color in red blue; do
  ffmpeg -hide_banner -loglevel error -nostdin -i "$fixtures/$color clip.mp4" -an -c:v mpeg4 -bf 0 -threads 1 \
    -video_track_timescale 25000 "$fixtures/$color-mpeg4.mp4"
done
cp "$fixtures/blue clip.mp4" "$fixtures/unselected.mp4"

cp -cR "$framework" "$app/Frameworks/"
cp -cR "$base/dsh-ios-runtime_DSHRuntime.bundle" "$app/"
cat > "$out/DSHWorkspacePOSIX.modulemap" <<EOF
module DSHWorkspacePOSIX {
    umbrella header "$root/Sources/DSHWorkspacePOSIX/include/DSHWorkspacePOSIX.h"
    export *
}
EOF
if ! xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 6 -target arm64-apple-ios17.0-simulator \
    -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" -I "$products" \
    -Xcc "-fmodule-map-file=$out/DSHWorkspacePOSIX.modulemap" -F "$app/Frameworks" \
    "$root/Examples/FFmpegConcatSmoke/FFmpegConcatSmoke.swift" \
    "$adapter/DSHMediaWorkspaceTool.swift" "$adapter/DSHMediaCommand.swift" \
    "$products/DSHRuntime.o" "$products/DSHWorkspacePOSIX.o" -framework DSHFFmpeg \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks -o "$app/$name" > "$out/compile.log" 2>&1; then
  cat "$out/compile.log" >&2
  exit 1
fi
cat > "$app/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>LSRequiresIPhoneOS</key><true/>
<key>UILaunchScreen</key><dict/>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
EOF
plutil -lint "$app/Info.plist"

engine_pid=''
model_pid=''
installed=false
cleanup() {
  local status=$?
  for pid in "$model_pid" "$engine_pid"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  done
  if $installed; then xcrun simctl uninstall "$device" "$bundle" || status=1; fi
  exit "$status"
}
trap cleanup EXIT
xcrun simctl install "$device" "$app"
installed=true
token="$(openssl rand -hex 32)"
node "$base/Engine/main.mjs" "$out/engine-ready.json" "$token" "$out/engine-data" > "$out/engine.log" 2>&1 &
engine_pid=$!
node "$root/Examples/FFmpegSmoke/model-fixture.mjs" "$out/model-port" > "$out/model.log" 2>&1 &
model_pid=$!
for attempt in {1..20}; do
  [[ -s "$out/engine-ready.json" && -s "$out/model-port" ]] && break
  kill -0 "$engine_pid" "$model_pid"
  sleep 1
done
engine_port="$(plutil -extract port raw -o - "$out/engine-ready.json")"
SIMCTL_CHILD_DSH_CONCAT_ENGINE_PORT="$engine_port" SIMCTL_CHILD_DSH_CONCAT_ENGINE_TOKEN="$token" \
  SIMCTL_CHILD_DSH_CONCAT_MODEL_PORT="$(cat "$out/model-port")" SIMCTL_CHILD_DSH_CONCAT_ENGINE_WORKSPACE="$out/engine-workspace" \
  xcrun simctl launch "$device" "$bundle"
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
report="$container/Documents/report.json"
for attempt in {1..45}; do
  [[ -s "$report" ]] && break
  sleep 1
done
cp "$report" "$out/report.json"
cat "$out/report.json"
printf '\n'
if [[ "$(plutil -extract passed raw -o - "$out/report.json")" != true ]]; then exit 1; fi
cp "$container/Documents/approved-concat.mp4" "$out/approved-concat.mp4"
python3 - "$fixtures" "$out" <<'PY'
import json
from pathlib import Path
import subprocess
import sys

fixtures, output = map(Path, sys.argv[1:])

def packets(path, stream):
    result = subprocess.run(
        ['ffprobe', '-v', 'error', '-select_streams', stream, '-show_packets', '-show_data_hash', 'sha256',
         '-show_entries', 'packet=pts,dts,duration,data_hash', '-of', 'json', str(path)],
        check=True, capture_output=True,
    )
    return json.loads(result.stdout)['packets']

receipt = {}
for kind, stream in [('video', 'v:0'), ('audio', 'a:0')]:
    first = packets(fixtures / 'red clip.mp4', stream)
    second = packets(fixtures / 'blue clip.mp4', stream)
    joined = packets(output / 'approved-concat.mp4', stream)
    # FFmpeg marks each input AAC primer with a negative PTS. It is outside the audible clip.
    expected = [packet['data_hash'] for packet in first + second if int(packet['pts']) >= 0]
    assert expected == [packet['data_hash'] for packet in joined], f'{kind} packet payload or order changed'
    next_pts = 0
    for packet in joined:
        assert packet['pts'] == packet['dts'] == next_pts, f'{kind} packet timeline is discontinuous'
        next_pts += int(packet['duration'])
    receipt[kind] = {'packetCount': len(joined), 'sourcePayloadHashesEqualInOrder': True, 'continuousTimestamps': True}
(output / 'packet-checks.json').write_text(json.dumps(receipt, indent=2) + '\n')
PY
