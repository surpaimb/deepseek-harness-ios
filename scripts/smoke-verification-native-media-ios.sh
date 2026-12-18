#!/usr/bin/env bash
set -euo pipefail
if [[ $# -lt 1 || $# -gt 2 ]]; then
  printf 'Usage: %s simulator-UDID [DSHVerification.xcodeproj|existing-simulator.app]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
simulator="$1"
target="${2:-$root/Examples/VerificationApp/DSHVerification.xcodeproj}"
target="${target%/}"
run="$(uuidgen)"
output="$root/.artifacts/verification-native-media-$run"
bundle="dev.dshruntime.verification.native-media-smoke"
reuse_app=0
mkdir -p "$output"
printf 'Native media smoke artifacts: %s\n' "$output"

if [[ "$target" == *.app ]]; then
  reuse_app=1
  app="$target"
  bundle="$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")"
  [[ "$bundle" =~ ^[a-zA-Z0-9._-]+$ ]]
else
  if ! xcodebuild -project "$target" -scheme DSHVerification -configuration Debug \
      -destination 'generic/platform=iOS Simulator' -derivedDataPath "$output/build" -jobs 2 \
      ARCHS=arm64 ONLY_ACTIVE_ARCH=YES PRODUCT_BUNDLE_IDENTIFIER="$bundle" \
      CODE_SIGNING_ALLOWED=NO build >"$output/build.log" 2>&1; then
    tail -n 70 "$output/build.log" >&2
    exit 1
  fi
  app="$output/build/Build/Products/Debug-iphonesimulator/DSHVerification.app"
fi

test -f "$app/Frameworks/Python.framework/Python"
test -f "$app/Frameworks/DSHFFmpeg.framework/Licenses/COPYING.LGPLv2.1"
test -f "$app/PythonResources/Licenses/CPython.txt"
model_options=()
launch_options=()
if [[ -n "${DSH_FFMPEG_VERSION:-}" ]]; then
  case "$DSH_FFMPEG_VERSION" in
    9.1|9.0.2) ;;
    *) printf 'Unsupported FFmpeg version: %s\n' "$DSH_FFMPEG_VERSION" >&2; exit 2 ;;
  esac
  ffmpeg="$app/Frameworks/DSHFFmpeg.framework"
  if [[ "$(head -n 1 "$ffmpeg/Licenses/SourceVersion.txt")" != "FFmpeg $DSH_FFMPEG_VERSION" ||
        "$(plutil -extract CFBundleShortVersionString raw -o - "$ffmpeg/Info.plist")" != "$DSH_FFMPEG_VERSION" ]]; then
    printf 'The App does not declare FFmpeg %s in both its source notice and framework version.\n' "$DSH_FFMPEG_VERSION" >&2
    exit 1
  fi
  model_options+=("$DSH_FFMPEG_VERSION")
  launch_options+=(--dsh-native-media-verify-ffmpeg-version)
fi
python_version="$(plutil -extract pythonVersion raw -o - "$app/PythonResources/packages/DSHPythonPackages.lock.json")"
case "$python_version" in
  3.15.2) test -f "$app/PythonResources/Licenses/CPython-iOS-Source.txt" ;;
  3.14.10) test -f "$app/PythonResources/Licenses/BeeWare-Python-Apple-support.txt" ;;
  *) printf 'Unsupported bundled CPython version: %s\n' "$python_version" >&2; exit 1 ;;
esac
if [[ -n "${DSH_CPYTHON_VERSION:-}" && "$python_version" != "$DSH_CPYTHON_VERSION" ]]; then
  printf 'Expected CPython %s in the app package, found %s.\n' "$DSH_CPYTHON_VERSION" "$python_version" >&2
  exit 1
fi
test -f "$app/PythonResources/packages/wcwidth-0.2.14.dist-info/licenses/LICENSE"
test -f "$app/PythonResources/app/dsh_workspace_text.py"
if [[ -n "$(find "$app/PythonResources" -name '*.so' -print -quit)" ]]; then
  printf 'Unexpected raw shared object in Python resources\n' >&2
  exit 1
fi

xcrun simctl bootstatus "$simulator" -b
model_pid=''
installed=0
cleanup() {
  if [[ -n "$model_pid" ]]; then
    kill "$model_pid" >/dev/null 2>&1 || true
    wait "$model_pid" 2>/dev/null || true
  fi
  if [[ "$installed" == 1 ]]; then
    xcrun simctl uninstall "$simulator" "$bundle" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
xcrun simctl install "$simulator" "$app"
if [[ "$reuse_app" == 0 ]]; then installed=1; fi
node "$root/Examples/VerificationApp/NativeMedia/model-fixture.mjs" "$output/port" "$python_version" \
  "${model_options[@]:+"${model_options[@]}"}" >"$output/model.log" 2>&1 &
model_pid=$!
for ((attempt=0; attempt<10; attempt++)); do
  [[ -s "$output/port" ]] && break
  sleep 1
done
test -s "$output/port"
xcrun simctl launch --terminate-running-process "$simulator" "$bundle" --dsh-native-media-smoke "$run" "$(cat "$output/port")" \
  "${launch_options[@]:+"${launch_options[@]}"}"
container="$(xcrun simctl get_app_container "$simulator" "$bundle" data)"
report="$container/Documents/native-media-$run.json"
for ((attempt=0; attempt<45; attempt++)); do
  [[ -f "$report" ]] && break
  sleep 1
done
if [[ ! -f "$report" ]]; then
  tail -n 40 "$output/model.log" >&2
  exit 1
fi
cp "$report" "$output/report.json"
if [[ "$(plutil -extract passed raw -o - "$output/report.json")" != true ]]; then
  tail -n 40 "$output/model.log" >&2
  exit 1
fi
plutil -extract checks json -o - "$output/report.json" | node --input-type=module -e '
  import { readFileSync } from "node:fs";
  const checks = JSON.parse(readFileSync(0, "utf8"));
  if (!["allow-ffprobe-command", "deny-ffmpeg-command"].every(check => checks.includes(check))) {
    throw new Error("The app did not report both FFmpeg command approval cases.");
  }
'
plutil -insert verifiedCPythonVersion -string "$python_version" "$output/report.json"
if [[ -n "${DSH_NODE_MOBILE_VERSION:-}" ]]; then
  if [[ "$(plutil -extract mobileVersion raw -o - "$output/report.json")" != "$DSH_NODE_MOBILE_VERSION" ]]; then
    printf 'The App did not run embedded NodeMobile %s.\n' "$DSH_NODE_MOBILE_VERSION" >&2
    exit 1
  fi
fi
if [[ -n "${DSH_FFMPEG_VERSION:-}" ]]; then
  if ! plutil -extract checks json -o - "$output/report.json" | grep -Fq '"allow-ffprobe-version"'; then
    printf 'The App did not report the approved FFprobe version check.\n' >&2
    exit 1
  fi
  plutil -insert verifiedFFmpegVersion -string "$DSH_FFMPEG_VERSION" "$output/report.json"
fi
plutil -p "$output/report.json"
