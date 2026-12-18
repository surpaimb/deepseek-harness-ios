#!/usr/bin/env bash
set -euo pipefail

scenario=local
case "${1:-}" in
  --catalog) scenario=catalog; shift ;;
  --alarms) scenario=alarms; shift ;;
esac
if [[ $# -lt 1 || $# -gt 2 ]]; then
  printf 'Usage: %s [--catalog | --alarms] <simulator-UDID> [built-verification-app | --installed]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
project="$root/Examples/VerificationApp"
device="$1"
app="${2:-$root/.artifacts/verification-simulator/Build/Products/Debug-iphonesimulator/DSHVerification.app}"
bundle_id=dev.dshruntime.verification
artifact_name=verification-local-js-ui
test_class=VerificationLocalJavaScriptUITests
result_name=local-javascript.xcresult
case "$scenario" in
  catalog) artifact_name=verification-quickjs-catalog-ui; test_class=VerificationQuickJSPluginCatalogUITests ;;
  alarms) artifact_name=verification-alarms-ui; test_class=VerificationWorkspaceAlarmsUITests; result_name=workspace-alarms.xcresult ;;
esac
artifacts="$root/.artifacts/$artifact_name/$(uuidgen)"
runner="$root/.artifacts/mini-app-widget/runner"
scheme=DSHMiniAppWidgetUITests
mkdir -p "$artifacts"
xcrun simctl bootstatus "$device" -b

if [[ "$app" != --installed ]]; then
  codesign --force --sign - --timestamp=none --entitlements "$project/MiniAppWidget/Widget.entitlements" \
    "$app/PlugIns/DSHMiniAppWidget.appex"
  codesign --force --sign - --timestamp=none --entitlements "$project/ShareInboxExtension/Share.entitlements" \
    "$app/PlugIns/DSHVerificationShareInbox.appex"
  codesign --force --sign - --timestamp=none --entitlements "$project/MiniAppWidgetShared/Host.entitlements" "$app"
  xcrun simctl install "$device" "$app"
fi
installed="$(xcrun simctl get_app_container "$device" "$bundle_id" app)"
[[ -s "$installed/QuickJSLicenses/QuickJS.txt" ]]

if [[ "$scenario" == catalog ]]; then
  DSH_MODEL_FIXTURE_DIAGNOSTICS=1 node "$project/mock-quickjs-plugin-catalog.mjs" \
    "$artifacts/ready.json" "$artifacts/requests.ndjson" > "$artifacts/model.log" 2>&1 &
else
  DSH_MODEL_FIXTURE_DIAGNOSTICS=1 node "$project/mock-model.mjs" 0 > "$artifacts/model.log" 2>&1 &
fi
model_pid=$!
cleanup() {
  kill "$model_pid" >/dev/null 2>&1 || true
  wait "$model_pid" 2>/dev/null || true
}
trap cleanup EXIT
deadline=$((SECONDS + 10))
if [[ "$scenario" == catalog ]]; then
  while [[ ! -s "$artifacts/ready.json" ]] && (( SECONDS < deadline )); do sleep 1; done
  [[ -s "$artifacts/ready.json" ]]
  runner_environment=("TEST_RUNNER_DSH_QUICKJS_CATALOG_UI_FIXTURE=$(cat "$artifacts/ready.json")")
else
  endpoint=""
  while (( SECONDS < deadline )); do
    endpoint="$(sed -n 's/^Simulator model endpoint: //p' "$artifacts/model.log")"
    if [[ -n "$endpoint" ]]; then break; fi
    sleep 1
  done
  [[ "$endpoint" =~ ^http://127\.0\.0\.1:[0-9]+$ ]]
  if [[ "$scenario" == alarms ]]; then
    runner_environment=("TEST_RUNNER_DSH_VERIFICATION_ALARM_MODEL=$endpoint")
  else
    runner_environment=("TEST_RUNNER_DSH_VERIFICATION_LOCAL_JS_MODEL=$endpoint")
  fi
fi

test_project="$project/WidgetUITests"
xcodegen generate --spec "$test_project/project.yml" --project "$test_project" > "$artifacts/project.log"
build_settings=(-project "$test_project/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$runner"
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO)
if ! xcodebuild "${build_settings[@]}" build-for-testing > "$artifacts/build.log" 2>&1; then
  tail -n 60 "$artifacts/build.log" >&2
  exit 1
fi
if ! env "${runner_environment[@]}" \
    xcodebuild "${build_settings[@]}" -collect-test-diagnostics never \
      -only-testing:"$scheme/$test_class" \
      -resultBundlePath "$artifacts/$result_name" test-without-building > "$artifacts/test.log" 2>&1; then
  tail -n 60 "$artifacts/test.log" >&2
  printf 'Verification UI results: %s\n' "$artifacts" >&2
  exit 1
fi
xcrun xcresulttool get test-results summary --path "$artifacts/$result_name" --compact |
  node -e 'const result = JSON.parse(require("node:fs").readFileSync(0, "utf8")); if (result.passedTests !== 1 || result.failedTests !== 0) process.exit(1)'
if [[ "$scenario" == catalog ]]; then
  node - "$artifacts/requests.ndjson" <<'JS'
const { deepEqual, ok } = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const requests = readFileSync(process.argv[2], 'utf8').trim().split('\n').map(line => JSON.parse(line));
deepEqual(requests.map(({ path }) => path), [
  '/catalog.json', '/archives/bad.json', '/archives/v1.json', '/catalog.json', '/archives/v2.json', '/catalog.json',
]);
ok(requests.every(({ authenticated }) => !authenticated));
JS
fi
printf 'Verification UI (%s) passed: %s\n' "$scenario" "$artifacts"
