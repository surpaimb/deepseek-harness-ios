#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 && $# -ne 2 ]]; then
  printf 'Usage: %s <simulator-UDID> [Debug-verification-app]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
app="${2:-$root/.artifacts/verification-simulator/Build/Products/Debug-iphonesimulator/DSHVerification.app}"
bundle_id="$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")"
run_id="$(uuidgen)"
artifacts="$root/.artifacts/math-ios-$run_id"
mkdir -p "$artifacts"

xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
container="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"
xcrun simctl launch --terminate-running-process "$device" "$bundle_id" --dsh-math-smoke "$run_id"
report="$container/Documents/DSHMath-$run_id.json"
deadline=$((SECONDS + 30))
until [[ -f "$report" ]] || (( SECONDS >= deadline )); do sleep 1; done
if [[ ! -f "$report" ]]; then
  printf 'No formula report from the Debug verification app.\n' >&2
  exit 1
fi
cp "$report" "$artifacts/report.json"
cat "$artifacts/report.json"
printf '\nReport: %s\n' "$artifacts/report.json"
[[ "$(plutil -extract passed raw -o - "$report")" == true ]]
