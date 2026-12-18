#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: %s <simulator-UDID>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
scheme=DSHMiniAppSmoke
bundle_id=dev.dshruntime.mini-app-smoke
run_id="$(uuidgen)"
artifacts="$root/.artifacts/mini-app-smoke-$run_id"
mkdir -p "$artifacts"
cp "$root/Examples/MiniAppSmoke/"{project.yml,MiniAppSmoke.swift,ReactMiniAppChecks.swift,CatalogMiniAppChecks.swift} "$artifacts/"
if ! "$root/scripts/build-mini-app-react-assets.sh" "$artifacts/ReactMiniAppAssets" > "$artifacts/react-assets.log" 2>&1; then
  tail -n 50 "$artifacts/react-assets.log" >&2
  exit 1
fi
xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"
if ! xcodebuild -project "$artifacts/$scheme.xcodeproj" -scheme "$scheme" \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$artifacts/build" \
  -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build > "$artifacts/build.log" 2>&1; then
  tail -n 80 "$artifacts/build.log" >&2
  exit 1
fi

xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$artifacts/build/Build/Products/Debug-iphonesimulator/$scheme.app"
fixture_pid=""
cleanup() {
  if [[ -n "$fixture_pid" ]]; then
    kill "$fixture_pid" >/dev/null 2>&1 || true
    wait "$fixture_pid" >/dev/null 2>&1 || true
  fi
  xcrun simctl uninstall "$device" "$bundle_id" >/dev/null 2>&1 || true
}
trap cleanup EXIT

node "$root/Examples/MiniAppSmoke/mock-catalog.mjs" > "$artifacts/network.log" 2>&1 &
fixture_pid=$!
deadline=$((SECONDS + 10))
until [[ -s "$artifacts/network.log" ]] || (( SECONDS >= deadline )); do sleep 1; done
read -r port publisher_key < "$artifacts/network.log"
[[ "$port" =~ ^[0-9]+$ && -n "$publisher_key" ]]

container="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"
xcrun simctl launch --terminate-running-process "$device" "$bundle_id" "$run_id" "$port" "$publisher_key"
report="$container/Documents/$run_id.json"
deadline=$((SECONDS + 90))
until [[ -f "$report" ]] || (( SECONDS >= deadline )); do sleep 1; done
if [[ ! -f "$report" ]]; then
  printf 'No Mini App smoke report. Logs: %s\n' "$artifacts" >&2
  exit 1
fi
cp "$report" "$artifacts/report.json"
cat "$artifacts/report.json"
printf '\n'
[[ "$(plutil -extract passed raw -o - "$report")" == true ]]
[[ "$(rg -c '^GET /baseline$' "$artifacts/network.log")" == 1 ]]
[[ "$(rg -c '^GET /catalog/packages/1\.json$' "$artifacts/network.log")" == 2 ]]
[[ "$(rg -c '^GET /catalog/packages/2\.json$' "$artifacts/network.log")" == 1 ]]
if rg -vq '^[0-9]+ [A-Za-z0-9+/]+=*$|^GET /(baseline|catalog/(mini-apps|redirect)\.json|catalog/packages/[12]\.json)$|^POST /mode/[a-z-]+$' "$artifacts/network.log"; then
  printf 'A Mini App made an unexpected network or redirect request. Logs: %s\n' "$artifacts" >&2
  exit 1
fi
printf 'Mini App catalog, lifecycle, and isolated web view checks passed. Reports: %s\n' "$artifacts"
