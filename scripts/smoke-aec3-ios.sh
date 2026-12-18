#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf 'Usage: %s [simulator-UDID|--device-build]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="${1:-}"
build="${DSH_AEC3_BUILD_DIR:-$root/.artifacts/aec3-ios}"
framework="$build/DSHAEC3.xcframework"
if [[ ! -d "$framework" ]]; then "$root/scripts/build-aec3-ios.sh" "$build"; fi

run_id="$(uuidgen)"
artifacts="$root/.artifacts/aec3-smoke-$run_id"
mkdir -p "$artifacts"
printf 'AEC3 smoke artifacts: %s\n' "$artifacts"
cp "$root/Examples/AEC3Smoke/project.yml" "$root/Examples/AEC3Smoke/AEC3SmokeApp.swift" \
  "$root/Optional/AEC3/DSHVoiceEchoCanceller.swift" "$root/Optional/AEC3/DSHLiveEchoPCM.swift" "$artifacts/"
cp -R "$framework" "$artifacts/"

scheme=DSHAEC3Smoke
identifier=dev.dshruntime.aec3-smoke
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
  signing=(CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES)
fi
if ! xcodebuild "${flags[@]}" "${signing[@]}" -destination "$destination" build >"$artifacts/build.log" 2>&1; then
  tail -n 50 "$artifacts/build.log" >&2
  exit 1
fi
app="$artifacts/build/Build/Products/Debug-$suffix/$scheme.app"
test -f "$app/Frameworks/DSHAEC3.framework/Licenses/WebRTC-PATENTS.txt"
test -f "$app/Frameworks/DSHAEC3.framework/Licenses/Abseil-LICENSE.txt"
xcrun vtool -show-build "$app/Frameworks/DSHAEC3.framework/DSHAEC3" > "$artifacts/framework-platform.txt"
if [[ -z "$mode" || "$mode" == --device-build ]]; then exit 0; fi

xcrun simctl bootstatus "$mode" -b
xcrun simctl install "$mode" "$app"
trap 'xcrun simctl uninstall "$mode" "$identifier" >/dev/null 2>&1 || true' EXIT
SIMCTL_CHILD_DSH_AEC3_RUN_ID="$run_id" xcrun simctl launch "$mode" "$identifier"
container="$(xcrun simctl get_app_container "$mode" "$identifier" data)"
report="$container/Documents/aec3-$run_id.json"
for ((attempt=0; attempt<30; attempt++)); do
  [[ -f "$report" ]] && break
  sleep 1
done
test -s "$report"
cp "$report" "$artifacts/report.json"
plutil -p "$report"
[[ "$(plutil -extract passed raw -o - "$report")" == true ]]
[[ "$(plutil -extract invalidArgumentsRejected raw -o - "$report")" == true ]]
if plutil -extract live json -o /dev/null "$report" >/dev/null 2>&1; then
  [[ "$(plutil -extract live.pairedFrames raw -o - "$report")" == 450 ]]
  [[ "$(plutil -extract live.overflowDetected raw -o - "$report")" == true ]]
  [[ "$(plutil -extract live.missingRenderDiscarded raw -o - "$report")" == true ]]
fi
