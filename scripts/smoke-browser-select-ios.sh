#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# != 1 ]]; then
  printf 'Usage: %s <booted-iOS-simulator-UDID>\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
fixture="$root/Examples/NativePermissionsSmoke"
mkdir -p "$root/.artifacts"
out="$(mktemp -d "$root/.artifacts/browser-select-ios-XXXXXXXX")"
derived="${DSH_BROWSER_SELECT_BUILD_DIR:-$out/build}"
bundle="dev.dshruntime.browser-select-smoke.$(uuidgen | tr '[:upper:]' '[:lower:]')"
token="$(openssl rand -hex 32)"
engine_workspace="$out/workspace"
mkdir "$engine_workspace"
echo "Browser selection artifacts in $out"

engine_pid=""
model_pid=""
installed=false
cleanup() {
  local status=$?
  for pid in "$engine_pid" "$model_pid"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  done
  if $installed; then
    xcrun simctl terminate "$device" "$bundle" 2>/dev/null || true
    xcrun simctl uninstall "$device" "$bundle" || status=1
  fi
  exit "$status"
}
trap cleanup EXIT
xcrun simctl bootstatus "$device" -b >"$out/simulator.log"
xcodegen generate --spec "$fixture/project.yml" --project "$fixture" >"$out/project.log"
if ! xcodebuild -project "$fixture/DSHNativePermissionsSmoke.xcodeproj" -scheme DSHNativePermissionsSmoke \
    -destination "id=$device" -derivedDataPath "$derived" -jobs 2 CODE_SIGNING_ALLOWED=NO \
    PRODUCT_BUNDLE_IDENTIFIER="$bundle" build >"$out/build.log" 2>&1; then
  tail -45 "$out/build.log" >&2
  exit 1
fi
app="$derived/Build/Products/Debug-iphonesimulator/DSHNativePermissionsSmoke.app"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")" == "$bundle" ]]
test -s "$app/dsh-ios-runtime_DSHRuntime.bundle/BrowserEffects/ai-motion.js"
xcrun simctl install "$device" "$app"
installed=true

node "$root/engine/main.mjs" "$out/engine-ready.json" "$token" "$out/engine-data" >"$out/engine.log" 2>&1 &
engine_pid=$!
DSH_MODEL_FIXTURE_DIAGNOSTICS=1 node "$root/Examples/VerificationApp/mock-model.mjs" 0 >"$out/model.log" 2>&1 &
model_pid=$!
model_endpoint=""
for attempt in {1..20}; do
  model_endpoint="$(sed -n 's/^Simulator model endpoint: //p' "$out/model.log")"
  if [[ -n "$model_endpoint" && -s "$out/engine-ready.json" ]]; then break; fi
  kill -0 "$engine_pid" "$model_pid"
  sleep 1
done
[[ "$model_endpoint" =~ ^http://127\.0\.0\.1:[0-9]+$ ]]
engine_port="$(plutil -extract port raw -o - "$out/engine-ready.json")"
SIMCTL_CHILD_DSH_BROWSER_ENGINE_PORT="$engine_port" SIMCTL_CHILD_DSH_BROWSER_ENGINE_TOKEN="$token" \
SIMCTL_CHILD_DSH_BROWSER_MODEL_PORT="${model_endpoint##*:}" SIMCTL_CHILD_DSH_BROWSER_ENGINE_WORKSPACE="$engine_workspace" \
  xcrun simctl launch "$device" "$bundle" --dsh-browser-selection >>"$out/simulator.log"
documents="$(xcrun simctl get_app_container "$device" "$bundle" data)/Documents"
for attempt in {1..100}; do
  if [[ -s "$documents/browser-select-error.txt" ]]; then
    cp "$documents/browser-select-error.txt" "$out/error.txt"
    cat "$out/error.txt" >&2
    exit 1
  fi
  if [[ -s "$documents/browser-select.json" && -s "$documents/browser-scroll-regions.json" ]]; then break; fi
  sleep 1
done
shopt -s nullglob
results=("$documents"/browser-*.json "$documents"/browser-*.png "$documents"/page-controller.json)
(( ${#results[@]} > 0 ))
cp "${results[@]}" "$out/"
[[ "$(plutil -extract passed raw -o - "$out/browser-select.json")" == true ]]
[[ "$(plutil -extract passed raw -o - "$out/browser-scroll-regions.json")" == true ]]
echo "Approved WebKit selection and scoped scrolling passed: $out"
