#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s <simulator-UDID> [--location-fixture] [--actions-fixture] [--watch-fixture] [--photos-fixture]\n' "$0" >&2
  exit 2
}

if [[ $# -lt 1 ]]; then usage; fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
shift
location_fixture=false
actions_fixture=false
watch_fixture=false
photos_fixture=false
for mode in "$@"; do
  case "$mode" in
    --location-fixture) location_fixture=true ;;
    --actions-fixture) actions_fixture=true ;;
    --watch-fixture) watch_fixture=true ;;
    --photos-fixture) photos_fixture=true ;;
    *) usage ;;
  esac
done
example="$root/Examples/NativePermissionsSmoke"
scheme=DSHNativePermissionsSmoke
bundle_id=dev.dshruntime.native-permissions-smoke
run_id="$(uuidgen)"
artifacts="$root/.artifacts/native-permissions-smoke/$run_id"
mkdir -p "$artifacts"

xcodegen generate --spec "$example/project.yml" --project "$example"
if ! xcodebuild -project "$example/$scheme.xcodeproj" -scheme "$scheme" \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$artifacts/build" \
  -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build > "$artifacts/build.log" 2>&1; then
  tail -n 80 "$artifacts/build.log" >&2
  exit 1
fi

xcrun simctl bootstatus "$device" -b
app="$artifacts/build/Build/Products/Debug-iphonesimulator/$scheme.app"
xcrun simctl install "$device" "$app"
fixture_pid=""
cleanup() {
  if [[ -n "$fixture_pid" ]]; then
    kill "$fixture_pid" >/dev/null 2>&1 || true
    wait "$fixture_pid" >/dev/null 2>&1 || true
  fi
  if [[ "$location_fixture" == true ]]; then
    xcrun simctl location "$device" clear >/dev/null 2>&1 || true
    xcrun simctl privacy "$device" reset location "$bundle_id" >/dev/null 2>&1 || true
  fi
  if [[ "$actions_fixture" == true ]]; then
    xcrun simctl privacy "$device" reset calendar "$bundle_id" >/dev/null 2>&1 || true
    xcrun simctl privacy "$device" reset reminders "$bundle_id" >/dev/null 2>&1 || true
  fi
  if [[ "$photos_fixture" == true ]]; then
    xcrun simctl privacy "$device" reset photos-add "$bundle_id" >/dev/null 2>&1 || true
  fi
  xcrun simctl privacy "$device" reset contacts "$bundle_id" >/dev/null 2>&1 || true
  xcrun simctl uninstall "$device" "$bundle_id" >/dev/null 2>&1 || true
}
trap cleanup EXIT
container="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"

run_phase() {
  local phase="$1" report="$container/Documents/$run_id/$1.json" deadline
  xcrun simctl launch --terminate-running-process "$device" "$bundle_id" "$phase" "$run_id"
  deadline=$((SECONDS + 30))
  until [[ -f "$report" ]] || (( SECONDS >= deadline )); do sleep 1; done
  if [[ ! -f "$report" ]]; then
    printf 'No native capability report for %s.\n' "$phase" >&2
    return 1
  fi
  cp "$report" "$artifacts/$phase.json"
  cat "$report"
  printf '\n'
  [[ "$(plutil -extract passed raw -o - "$report")" == true ]]
}

xcrun simctl privacy "$device" reset contacts "$bundle_id"
run_phase reset
xcrun simctl privacy "$device" grant contacts "$bundle_id"
run_phase granted
xcrun simctl privacy "$device" revoke contacts "$bundle_id"
run_phase revoked
run_phase selections
if [[ "$photos_fixture" == true ]]; then
  camera_roll="$(xcrun simctl getenv "$device" SIMULATOR_SHARED_RESOURCES_DIRECTORY)/Media/DCIM"
  [[ -d "$camera_roll" ]]
  xcrun simctl privacy "$device" reset photos-add "$bundle_id"
  run_phase photoAddReset
  xcrun simctl privacy "$device" grant photos-add "$bundle_id"
  touch "$artifacts/photo-add-start"
  run_phase photoAddGranted
  expected_photo="$container/Documents/$run_id/synthetic-photo.png"
  [[ -f "$expected_photo" ]]
  stored_photo=false
  deadline=$((SECONDS + 10))
  while (( SECONDS < deadline )); do
    while IFS= read -r -d '' photo; do
      if cmp -s "$expected_photo" "$photo"; then
        stored_photo=true
        break
      fi
    done < <(find "$camera_roll" -newer "$artifacts/photo-add-start" -type f -iname '*.png' -print0)
    [[ "$stored_photo" == false ]] || break
    sleep 1
  done
  printf '{"passed":%s,"storedBytesMatch":%s}\n' "$stored_photo" "$stored_photo" |
    tee "$artifacts/photoAddReadback.json"
  [[ "$stored_photo" == true ]]
  xcrun simctl privacy "$device" revoke photos-add "$bundle_id"
  run_phase photoAddRevoked
fi
if [[ "$watch_fixture" == true ]]; then run_phase watchUnavailable; fi
if [[ "$location_fixture" == true ]]; then
  xcrun simctl location "$device" set 51.4779,0.0
  xcrun simctl privacy "$device" grant location "$bundle_id"
  run_phase locationGranted
  xcrun simctl privacy "$device" revoke location "$bundle_id"
  run_phase locationRevoked
fi
if [[ "$actions_fixture" == true ]]; then
  xcrun simctl privacy "$device" grant calendar "$bundle_id"
  xcrun simctl privacy "$device" grant reminders "$bundle_id"
  run_phase eventWritesGranted
  xcrun simctl privacy "$device" revoke calendar "$bundle_id"
  xcrun simctl privacy "$device" revoke reminders "$bundle_id"
  run_phase eventWritesRevoked

  python3 -u "$example/browser-fixture.py" > "$artifacts/browser-network.log" 2>&1 &
  fixture_pid=$!
  deadline=$((SECONDS + 10))
  until [[ -s "$artifacts/browser-network.log" ]] || (( SECONDS >= deadline )); do sleep 1; done
  read -r allowed denied < "$artifacts/browser-network.log"
  [[ "$allowed" =~ ^[0-9]+$ && "$denied" =~ ^[0-9]+$ ]]
  SIMCTL_CHILD_DSH_BROWSER_ALLOWED_PORT="$allowed" SIMCTL_CHILD_DSH_BROWSER_DENIED_PORT="$denied" run_phase browser
  [[ "$(sed -n '/^canary /p' "$artifacts/browser-network.log")" == 'canary /baseline' ]]
fi
printf 'iOS simulator native capability checks passed. Reports: %s\n' "$artifacts"
