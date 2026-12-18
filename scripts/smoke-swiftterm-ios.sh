#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: %s <iPad-simulator-UDID|--simulator-build|--device-build>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="$1"
scheme=DSHSwiftTermSmoke
bundle_id=dev.dshruntime.swiftterm-smoke
run_id="$(uuidgen)"
artifacts="$root/.artifacts/swiftterm-ios-$run_id"
mkdir -p "$artifacts"
printf 'SwiftTerm iOS artifacts: %s\n' "$artifacts"
"$root/scripts/prepare-swiftterm-ios.sh"
cp "$root/Examples/SwiftTermSmoke/"{project.yml,SwiftTermSmokeApp.swift,NodeBridge.h} "$artifacts/"
"$root/scripts/stage-ios-engine.sh" "$artifacts/Engine"
xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"

flags=(-project "$artifacts/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$artifacts/build"
  -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO)
if [[ "$mode" == --device-build ]]; then
  destination='generic/platform=iOS'
  suffix=iphoneos
else
  destination='generic/platform=iOS Simulator'
  suffix=iphonesimulator
fi

if ! xcodebuild "${flags[@]}" -destination "$destination" build > "$artifacts/build.log" 2>&1; then
  tail -n 60 "$artifacts/build.log" >&2
  exit 1
fi
app="$artifacts/build/Build/Products/Debug-$suffix/$scheme.app"
xcrun vtool -show-build "$app/$scheme" > "$artifacts/app-platform.txt"
license="$(find "$app" -path '*/SwiftTerm_SwiftTerm.bundle/LICENSE' -print -quit)"
test -n "$license"
cmp "$license" "$root/Optional/SwiftTermTerminal/Vendor/SwiftTerm/LICENSE"
printf 'Built app: %s\n' "$app"
if [[ "$mode" == --device-build || "$mode" == --simulator-build ]]; then exit 0; fi

xcrun simctl bootstatus "$mode" -b
xcrun simctl install "$mode" "$app"
cleanup() { xcrun simctl uninstall "$mode" "$bundle_id" >/dev/null 2>&1 || true; }
trap cleanup EXIT
SIMCTL_CHILD_DSH_SWIFTTERM_SMOKE_RUN="$run_id" xcrun simctl launch "$mode" "$bundle_id"
container="$(xcrun simctl get_app_container "$mode" "$bundle_id" data)"
report="$container/Documents/swiftterm-$run_id.json"
deadline=$((SECONDS + 45))
until [[ -f "$report" ]] || (( SECONDS >= deadline )); do sleep 1; done
if [[ ! -f "$report" ]]; then
  printf 'No SwiftTerm report written.\n' >&2
  exit 1
fi
cp "$report" "$artifacts/report.json"
plutil -p "$artifacts/report.json"
[[ "$(plutil -extract passed raw -o - "$report")" == true ]]
xcrun simctl io "$mode" screenshot "$artifacts/terminal.png"
