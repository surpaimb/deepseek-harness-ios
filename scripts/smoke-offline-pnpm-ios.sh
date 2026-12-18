#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: %s <simulator-UDID|--simulator-build|--device-build>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="$1"
scheme=DSHOfflinePnpm
bundle_id=dev.dshruntime.offline-pnpm
run_id="$(uuidgen)"
artifacts="$root/.artifacts/offline-pnpm-ios-$run_id"
mkdir -p "$artifacts"
printf 'Offline pnpm iOS artifacts: %s\n' "$artifacts"
cp "$root/Examples/OfflinePnpmSmoke/"{project.yml,OfflinePnpmApp.swift,NodeBridge.h} "$artifacts/"
if [[ "${DSH_COMPATIBILITY_SMOKE:-0}" == 1 ]]; then
  export DSH_INCLUDE_OFFICIAL_CLI=1 DSH_INCLUDE_DS_BOT_ROUTING=1
fi
DSH_INCLUDE_OFFLINE_PNPM=1 "$root/scripts/stage-ios-engine.sh" "$artifacts/Engine"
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
  tail -n 70 "$artifacts/build.log" >&2
  exit 1
fi
app="$artifacts/build/Build/Products/Debug-$suffix/$scheme.app"
xcrun vtool -show-build "$app/$scheme" > "$artifacts/app-platform.txt"
test -f "$app/Engine/OfflinePackages/cli/LICENSE"
test -f "$app/Engine/OfflinePackages/profiles/spdx-licenses/store/v11/index.db"
if [[ "${DSH_COMPATIBILITY_SMOKE:-0}" == 1 ]]; then
  test -f "$app/Engine/OfficialCLI/launcher/LICENSE"
  test -f "$app/Engine/DSBotRouting/LICENSE"
fi
printf 'Built app: %s\n' "$app"
if [[ "$mode" == --device-build || "$mode" == --simulator-build ]]; then exit 0; fi

xcrun simctl bootstatus "$mode" -b
xcrun simctl install "$mode" "$app"
cleanup() { xcrun simctl uninstall "$mode" "$bundle_id" >/dev/null 2>&1 || true; }
trap cleanup EXIT
SIMCTL_CHILD_DSH_OFFLINE_PNPM_RUN="$run_id" SIMCTL_CHILD_DSH_COMPATIBILITY_SMOKE="${DSH_COMPATIBILITY_SMOKE:-0}" \
  xcrun simctl launch "$mode" "$bundle_id"
container="$(xcrun simctl get_app_container "$mode" "$bundle_id" data)"
report="$container/Documents/pnpm-$run_id.json"
deadline=$((SECONDS + 45))
until [[ -f "$report" ]] || (( SECONDS >= deadline )); do sleep 1; done
if [[ ! -f "$report" ]]; then
  printf 'No offline pnpm report written.\n' >&2
  exit 1
fi
cp "$report" "$artifacts/report.json"
plutil -p "$artifacts/report.json"
xcrun simctl io "$mode" screenshot "$artifacts/packages.png"
if [[ "$(plutil -extract passed raw -o - "$report")" != true ]]; then exit 1; fi
