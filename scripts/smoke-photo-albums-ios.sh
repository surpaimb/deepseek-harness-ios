#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# != 1 ]]; then
  printf 'Usage: %s <booted-test-simulator-UDID>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
fixture="$root/Examples/NativePermissionsSmoke"
mkdir -p "$root/.artifacts"
out="$(mktemp -d "$root/.artifacts/photo-albums-ios-XXXXXXXX")"
derived="${DSH_NATIVE_PERMISSIONS_BUILD_DIR:-$out/build}"
bundle="dev.dshruntime.native-permissions-smoke"
runner="$bundle.browser-upload-tests.xctrunner"
run_id="$(uuidgen)"
token="$(openssl rand -hex 32)"
mkdir "$out/workspace"
echo "Photo album results in $out"

engine_pid=""
model_pid=""
installed=false
cleanup() {
  local result=$?
  for pid in "$engine_pid" "$model_pid"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  done
  if $installed; then
    xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
    xcrun simctl privacy "$device" reset photos "$bundle" || result=1
    xcrun simctl privacy "$device" reset photos-add "$bundle" || result=1
    xcrun simctl uninstall "$device" "$bundle" || result=1
    if xcrun simctl get_app_container "$device" "$runner" >/dev/null 2>&1; then
      xcrun simctl uninstall "$device" "$runner" || result=1
    fi
  fi
  exit "$result"
}
trap cleanup EXIT

xcrun simctl bootstatus "$device" -b >"$out/simulator.log"
for installed_bundle in "$bundle" "$runner"; do
  if xcrun simctl get_app_container "$device" "$installed_bundle" >/dev/null 2>&1; then
    printf 'The fixture is already installed on the selected simulator. Use an unused fixture device.\n' >&2
    exit 1
  fi
done
xcodegen generate --spec "$fixture/project.yml" --project "$fixture" >"$out/project.log"
if ! xcodebuild -project "$fixture/DSHNativePermissionsSmoke.xcodeproj" -scheme DSHNativePermissionsSmoke \
    -destination "id=$device" -derivedDataPath "$derived" -jobs 2 CODE_SIGNING_ALLOWED=NO \
    build-for-testing >"$out/build.log" 2>&1; then
  tail -45 "$out/build.log" >&2
  exit 1
fi
app="$derived/Build/Products/Debug-iphonesimulator/DSHNativePermissionsSmoke.app"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")" == "$bundle" ]]
xcrun simctl install "$device" "$app"
installed=true
documents="$(xcrun simctl get_app_container "$device" "$bundle" data)/Documents/$run_id"

node "$root/engine/main.mjs" "$out/engine-ready.json" "$token" "$out/engine-data" >"$out/engine.log" 2>&1 &
engine_pid=$!
node "$fixture/photo-album-model.mjs" "$out/model-port" >"$out/model.log" 2>&1 &
model_pid=$!
for attempt in {1..20}; do
  if [[ -s "$out/model-port" && -s "$out/engine-ready.json" ]]; then break; fi
  kill -0 "$engine_pid" "$model_pid"
  sleep 1
done
engine_port="$(plutil -extract port raw -o - "$out/engine-ready.json")"
model_port="$(cat "$out/model-port")"

phase() {
  local name="$1"
  SIMCTL_CHILD_DSH_PHOTO_ENGINE_PORT="$engine_port" SIMCTL_CHILD_DSH_PHOTO_ENGINE_TOKEN="$token" \
    SIMCTL_CHILD_DSH_PHOTO_MODEL_PORT="$model_port" SIMCTL_CHILD_DSH_PHOTO_WORKSPACE="$out/workspace" \
    xcrun simctl launch --terminate-running-process "$device" "$bundle" "$name" "$run_id" >>"$out/simulator.log"
  read_report "$name"
}

read_report() {
  local name="$1" report="$documents/$1.json"
  for attempt in {1..30}; do
    if [[ -s "$report" ]]; then break; fi
    sleep 1
  done
  if [[ ! -s "$report" ]]; then
    xcrun simctl io "$device" screenshot "$out/$name-timeout.png" >/dev/null 2>&1 || true
    printf 'No Photos report for %s\n' "$name" >&2
    return 1
  fi
  cp "$report" "$out/$name.json"
  cat "$report"
  printf '\n'
  [[ "$(plutil -extract passed raw -o - "$report")" == true ]]
}

phase photoAlbumsReset
testruns=("$derived/Build/Products"/DSHNativePermissionsSmoke_*.xctestrun)
[[ "${#testruns[@]}" == 1 && -f "${testruns[0]}" ]]
result=0
TEST_RUNNER_DSH_PHOTO_RUN_ID="$run_id" TEST_RUNNER_DSH_PHOTO_ENGINE_PORT="$engine_port" \
  TEST_RUNNER_DSH_PHOTO_ENGINE_TOKEN="$token" TEST_RUNNER_DSH_PHOTO_MODEL_PORT="$model_port" \
  TEST_RUNNER_DSH_PHOTO_WORKSPACE="$out/workspace" \
  xcodebuild -xctestrun "${testruns[0]}" -destination "id=$device" -parallel-testing-enabled NO \
  -only-testing:BrowserUploadSmokeTests/PhotoAlbumTests -resultBundlePath "$out/Photos.xcresult" \
  test-without-building >"$out/ui.log" 2>&1 || result=$?
if [[ "$result" -ne 0 ]]; then tail -30 "$out/ui.log" >&2; fi
documents="$(xcrun simctl get_app_container "$device" "$bundle" data)/Documents/$run_id"
read_report photoAlbumsGranted
[[ "$result" -eq 0 ]]
xcrun simctl privacy "$device" revoke photos "$bundle"
phase photoAlbumsRevoked
echo "Approved Photos album lifecycle passed: $out"
