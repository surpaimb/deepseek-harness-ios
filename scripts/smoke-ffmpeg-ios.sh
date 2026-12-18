#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf 'Usage: %s [simulator-UDID|--device-build]\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="${1:-}"
build="${DSH_FFMPEG_BUILD_DIR:-$root/.artifacts/ffmpeg-ios}"
framework_header="$build/DSHFFmpeg.xcframework/ios-arm64/DSHFFmpeg.framework/Headers/DSHFFmpeg.h"
if [[ ! -f "$framework_header" ]] || ! cmp -s "$root/Optional/FFmpeg/Include/DSHFFmpeg.h" "$framework_header"; then
  "$root/scripts/build-ffmpeg-ios.sh" "$build"
fi
run_id="$(uuidgen)"
artifacts="$root/.artifacts/ffmpeg-smoke-$run_id"
mkdir -p "$artifacts/MediaFixtures"
printf 'FFmpeg smoke artifacts: %s\n' "$artifacts"

cp "$root/Examples/FFmpegSmoke/project.yml" "$root/Examples/FFmpegSmoke/"*.swift \
  "$root/Examples/FFmpegSmoke/NodeBridge.h" "$root/Optional/FFmpeg/DSHMediaWorkspaceTool.swift" \
  "$root/Optional/FFmpeg/DSHMediaCommand.swift" "$artifacts/"
cp -R "$build/DSHFFmpeg.xcframework" "$artifacts/"
"$root/scripts/stage-ios-engine.sh" "$artifacts/Engine"
ffmpeg -hide_banner -loglevel error -nostdin \
  -f lavfi -i 'color=red:size=1024x576:rate=12:duration=1' \
  -f lavfi -i 'sine=frequency=440:sample_rate=44100:duration=1' \
  -threads 1 -c:v libx264 -pix_fmt yuv420p -c:a aac -movflags +faststart "$artifacts/MediaFixtures/fixture.mp4"
ffmpeg -hide_banner -loglevel error -nostdin -f lavfi -i 'color=blue:size=32x32:rate=2:duration=16' \
  -threads 1 -c:v mpeg4 -pix_fmt yuv420p "$artifacts/MediaFixtures/long-video.mp4"
ffmpeg -hide_banner -loglevel error -nostdin -f lavfi -i 'color=blue:size=128x80:rate=12:duration=1' \
  -itsoffset 0.25 -f lavfi -i 'sine=frequency=440:sample_rate=44100:duration=0.75' \
  -vf 'drawbox=x=0:y=0:w=40:h=30:color=red:t=fill,setsar=2/1' -threads 1 -c:v mpeg4 -c:a aac \
  -pix_fmt yuv420p "$artifacts/MediaFixtures/filter-pattern.mp4"
ffmpeg -hide_banner -loglevel error -nostdin -f lavfi \
  -i 'aevalsrc=if(lt(t\,0.25)\,0.1*sin(2*PI*220*t)\,if(lt(t\,0.75)\,0.25*sin(2*PI*440*t)\,0.75*sin(2*PI*660*t))):s=48000:d=1' \
  -c:a pcm_s16le "$artifacts/MediaFixtures/audio-pattern.wav"
ffmpeg -hide_banner -loglevel error -nostdin -f lavfi -i 'sine=frequency=330:sample_rate=16000:duration=63' \
  -c:a pcm_s16le "$artifacts/MediaFixtures/audio-long.wav"
ffmpeg -hide_banner -loglevel error -nostdin -f lavfi -i 'color=blue:size=32x32:rate=8:duration=1' \
  -f lavfi -i 'sine=frequency=220:sample_rate=48000:duration=1' \
  -f lavfi -i 'aevalsrc=0.2*sin(2*PI*440*t)|0.2*sin(2*PI*880*t):s=48000:d=1' \
  -map 0:v -map 1:a -map 2:a -threads 1 -c:v mpeg4 -c:a pcm_s16le "$artifacts/MediaFixtures/audio-tracks.mov"
ffmpeg -hide_banner -loglevel error -nostdin -f lavfi -i 'color=blue:size=128x80:rate=20:duration=3' \
  -itsoffset 1.25 -f lavfi -i 'aevalsrc=0.15*sin(2*PI*if(lt(t\,0.5)\,440\,660)*t):s=32000:d=1.5' \
  -vf "drawbox=x=0:y=0:w=128:h=80:color=red:t=fill:enable='lt(t,1)',drawbox=x=0:y=0:w=64:h=80:color=lime:t=fill:enable='between(t,1,1.999)'" \
  -threads 1 -c:v libx264 -bf 3 -c:a pcm_s16le -pix_fmt yuv420p "$artifacts/MediaFixtures/video-window.mov"
fixture="$artifacts/MediaFixtures/fixture.mp4"
ffmpeg -hide_banner -loglevel error -nostdin -i "$fixture" -itsoffset 0.25 -i "$fixture" \
  -map 0:v:0 -map 1:a:0 -c copy "$artifacts/MediaFixtures/delayed-aac.mp4"
ffmpeg -hide_banner -loglevel error -nostdin -itsoffset 0.25 -i "$fixture" -i "$fixture" \
  -map 0:v:0 -map 1:a:0 -c copy "$artifacts/MediaFixtures/leading-aac.mp4"
ffmpeg -hide_banner -loglevel error -nostdin -i "$fixture" -c:v copy -c:a pcm_s16le \
  "$artifacts/MediaFixtures/non-aac.mov"
ffmpeg -hide_banner -loglevel error -nostdin -i "$fixture" \
  -itsoffset 0.25 -f lavfi -i 'sine=frequency=523:sample_rate=32000:duration=0.73' \
  -map 0:v:0 -map 1:a:0 -c:v copy -c:a pcm_s16le "$artifacts/MediaFixtures/delayed-pcm.mov"
ffmpeg -hide_banner -loglevel error -nostdin -itsoffset 0.25 -i "$fixture" \
  -f lavfi -i 'sine=frequency=523:sample_rate=44100:duration=0.81' \
  -map 0:v:0 -map 1:a:0 -c:v copy -c:a pcm_s16le -ac 2 "$artifacts/MediaFixtures/leading-pcm.mov"
ffmpeg -hide_banner -loglevel error -nostdin -i "$fixture" \
  -f lavfi -i 'sine=frequency=523:sample_rate=32000:duration=15.1' \
  -map 0:v:0 -map 1:a:0 -c:v copy -c:a pcm_s16le "$artifacts/MediaFixtures/long-audio.mov"

scheme=DSHFFmpegSmoke
identifier=dev.dshruntime.ffmpeg-smoke
xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"
flags=(-project "$artifacts/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$artifacts/build" \
  -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES)
if [[ "$mode" == --device-build ]]; then
  destination='generic/platform=iOS'
  suffix=iphoneos
  signing=(CODE_SIGNING_ALLOWED=NO)
else
  destination='generic/platform=iOS Simulator'
  suffix=iphonesimulator
  signing=(CODE_SIGNING_ALLOWED=NO)
fi
if ! xcodebuild "${flags[@]}" "${signing[@]}" -destination "$destination" build >"$artifacts/build.log" 2>&1; then
  tail -n 65 "$artifacts/build.log" >&2
  exit 1
fi
app="$artifacts/build/Build/Products/Debug-$suffix/$scheme.app"
test -f "$app/Frameworks/DSHFFmpeg.framework/DSHFFmpeg"
test -f "$app/Frameworks/DSHFFmpeg.framework/Licenses/COPYING.LGPLv2.1"
xcrun vtool -show-build "$app/Frameworks/DSHFFmpeg.framework/DSHFFmpeg" >"$artifacts/framework-platform.txt"
if [[ -z "$mode" || "$mode" == --device-build ]]; then exit 0; fi

node "$root/Examples/FFmpegSmoke/model-fixture.mjs" "$artifacts/model-port" >"$artifacts/model.log" 2>&1 &
model_pid=$!
trap 'kill "$model_pid" >/dev/null 2>&1 || true' EXIT
for ((attempt=0; attempt<30; attempt++)); do
  [[ -f "$artifacts/model-port" ]] && break
  sleep 1
done
test -f "$artifacts/model-port"
xcrun simctl bootstatus "$mode" -b
xcrun simctl install "$mode" "$app"
trap 'kill "$model_pid" >/dev/null 2>&1 || true; xcrun simctl uninstall "$mode" "$identifier" >/dev/null 2>&1 || true' EXIT
SIMCTL_CHILD_DSH_FFMPEG_SMOKE_ID="$run_id" SIMCTL_CHILD_DSH_FFMPEG_MODEL_PORT="$(cat "$artifacts/model-port")" \
  xcrun simctl launch "$mode" "$identifier"
container="$(xcrun simctl get_app_container "$mode" "$identifier" data)"
report="$container/Documents/ffmpeg-$run_id.json"
for ((attempt=0; attempt<90; attempt++)); do
  [[ -f "$report" ]] && break
  sleep 1
done
test -f "$report"
cp "$report" "$artifacts/report.json"
plutil -p "$report"
for check in passed probe firstFramePNG audioWAV mpeg4Video videoDurationLimit cancelled \
  delayedAAC leadingAAC aacRequired delayedPCM leadingPCM audioDurationLimit missingAudio \
  approvedTool deniedTool selectedFilesOnly workspacePNG workspaceMP4 workspaceAAC workspaceEncodedAAC \
  upstreamProbeCommand ffmpegWorkspaceCommands approvedCommand deniedCommand filterPixels filterMP4AAC filterRejections \
  audioTrimAndGain audioEditRejections approvedAudioEdit deniedAudioEdit videoWindow videoWindowRejections \
  approvedVideoWindow deniedVideoWindow transposeOrientations transposeAspectAndAAC transposeRejections \
  resampledWAV resampledWAVRejections approvedAudioTrack deniedAudioTrack videoFrameCadence videoFrameCadenceRejections \
  approvedVideoFrameCadence deniedVideoFrameCadence; do
  [[ "$(plutil -extract "$check" raw -o - "$report")" == true ]]
done
for check in h264Video hevcVideo h264AAC h264Window; do
  result="$(plutil -extract "$check" raw -o - "$report")"
  [[ "$result" == passed || "$result" == unavailable ]]
done
