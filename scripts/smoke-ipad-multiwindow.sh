#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf 'Usage: %s [iPad-simulator-UDID|--device-build]\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="${1:-}"
scheme=DSHMultiWindowSmoke
bundle_id=dev.dshruntime.multiwindow-smoke
run_id="$(uuidgen)"
artifacts="$root/.artifacts/ipad-windows-$run_id"
mkdir -p "$artifacts"
printf 'iPad multiwindow artifacts: %s\n' "$artifacts"
cp "$root/Examples/MultiWindowSmoke/"{project.yml,MultiWindowApp.swift,ConversationWindow.swift,NodeBridge.h} "$artifacts/"
"$root/scripts/stage-ios-engine.sh" "$artifacts/Engine"
xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"
flags=(-project "$artifacts/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$artifacts/build"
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
  tail -n 70 "$artifacts/build.log" >&2
  exit 1
fi
app="$artifacts/build/Build/Products/Debug-$suffix/$scheme.app"
[[ "$(plutil -extract UIApplicationSceneManifest.UIApplicationSupportsMultipleScenes raw -o - "$app/Info.plist")" == true ]]
xcrun vtool -show-build "$app/$scheme" >"$artifacts/app-platform.txt"
printf 'Built app: %s\n' "$app"
if [[ -z "$mode" || "$mode" == --device-build ]]; then exit 0; fi

xcrun simctl bootstatus "$mode" -b
xcrun simctl install "$mode" "$app"
node "$root/Examples/MultiWindowSmoke/model-fixture.mjs" "$artifacts/model-port" >"$artifacts/model.log" 2>&1 &
model_pid=$!
cleanup_simulator() {
  kill "$model_pid" >/dev/null 2>&1 || true
  wait "$model_pid" 2>/dev/null || true
  xcrun simctl uninstall "$mode" "$bundle_id" >/dev/null 2>&1 || true
}
trap cleanup_simulator EXIT
for ((attempt=0; attempt<10; attempt++)); do
  [[ -s "$artifacts/model-port" ]] && break
  sleep 1
done
test -s "$artifacts/model-port"
SIMCTL_CHILD_DSH_WINDOWS_RUN_ID="$run_id" SIMCTL_CHILD_DSH_WINDOWS_MODEL_PORT="$(cat "$artifacts/model-port")" \
  xcrun simctl launch "$mode" "$bundle_id"
container="$(xcrun simctl get_app_container "$mode" "$bundle_id" data)"
report="$container/Documents/windows-$run_id.json"
for ((attempt=0; attempt<50; attempt++)); do
  [[ -f "$report" ]] && break
  sleep 1
done
if [[ ! -f "$report" ]]; then
  tail -n 20 "$artifacts/model.log" >&2
  printf 'No multiwindow report written.\n' >&2
  exit 1
fi
cp "$report" "$artifacts/report.json"
plutil -p "$artifacts/report.json"
[[ "$(plutil -extract passed raw -o - "$report")" == true ]]
rg -Fq 'Both initial session requests were pending before either response' "$artifacts/model.log"
rg -Fq 'Verified independent result for session A' "$artifacts/model.log"
rg -Fq 'Verified independent result for session B' "$artifacts/model.log"
