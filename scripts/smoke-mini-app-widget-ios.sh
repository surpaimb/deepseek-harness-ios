#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 3 || ( $# == 3 && ( "$2" != --installed || "$3" != --system-home-screen ) ) ]]; then
  printf 'Usage: %s <simulator-UDID> [path-to-Debug-iphonesimulator-app | --installed [--system-home-screen]]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
example="$root/Examples/VerificationApp"
device="$1"
app="${2:-$root/.artifacts/verification-simulator/Build/Products/Debug-iphonesimulator/DSHVerification.app}"
mode="${3:-}"
bundle=dev.dshruntime.verification
run="$(uuidgen)"
artifacts="$root/.artifacts/mini-app-widget/$run"
mkdir -p "$artifacts"
printf 'Mini App widget fixture artifacts in %s\n' "$artifacts"
runner="$example/WidgetUITests"
runner_build="$root/.artifacts/mini-app-widget/runner"
scheme=DSHMiniAppWidgetUITests
if [[ "$mode" == --system-home-screen ]]; then
  runner_build="$root/.artifacts/mini-app-widget/system-runner"
  placement_runner="dev.dshruntime.verification.widget-placement-tests"
  if xcrun simctl get_app_container "$device" "$placement_runner.xctrunner" app >/dev/null 2>&1; then
    printf 'The system placement test runner is already installed. Use another test simulator.\n' >&2
    exit 2
  fi
fi
runner_args=(-project "$runner/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$runner_build"
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO)
if [[ "$mode" == --system-home-screen ]]; then runner_args+=("PRODUCT_BUNDLE_IDENTIFIER=$placement_runner"); fi
xcodegen generate --spec "$runner/project.yml" --project "$runner" > "$artifacts/runner-project.log"
if ! xcodebuild "${runner_args[@]}" build-for-testing > "$artifacts/runner-build.log" 2>&1; then
  tail -n 50 "$artifacts/runner-build.log" >&2
  exit 1
fi
xcrun simctl bootstatus "$device" -b
if [[ "$app" == --installed ]]; then
  installed="$(xcrun simctl get_app_container "$device" "$bundle" app)"
  [[ -f "$installed/PlugIns/DSHMiniAppWidget.appex/Info.plist" ]]
else
  widget="$app/PlugIns/DSHMiniAppWidget.appex"
  [[ -f "$widget/Info.plist" ]]
  # Sign the Debug simulator products with the generated App Group entitlements.
  codesign --force --sign - --timestamp=none --entitlements "$example/MiniAppWidget/Widget.entitlements" "$widget"
  codesign --force --sign - --timestamp=none --entitlements "$example/MiniAppWidgetShared/Host.entitlements" "$app"
  xcrun simctl install "$device" "$app"
fi
data="$(xcrun simctl get_app_container "$device" "$bundle" data)"

report() {
  local phase="$1" file="$data/Documents/DSHMiniAppWidget-$run-$1.json" deadline=$((SECONDS + 30))
  while [[ ! -f "$file" ]] && (( SECONDS < deadline )); do sleep 0.25; done
  if [[ ! -f "$file" ]]; then printf 'Missing Mini App widget report for %s.\n' "$phase" >&2; return 1; fi
  cp "$file" "$artifacts/$phase.json"
  plutil -p "$file"
  [[ "$(plutil -extract passed raw -o - "$file")" == true ]]
}

phase() {
  xcrun simctl launch --terminate-running-process "$device" "$bundle" --dsh-mini-app-widget-smoke "$1" "$run"
  report "$1"
}

open_link() {
  local destination="$1"
  if ! TEST_RUNNER_DSH_MINI_APP_WIDGET_LINK="$link" \
    xcodebuild "${runner_args[@]}" -only-testing:"$scheme/MiniAppWidgetHandoffTests/testOpenFromSystem" \
      -resultBundlePath "$artifacts/$destination.xcresult" test-without-building \
      > "$artifacts/$destination.log" 2>&1; then
    tail -n 55 "$artifacts/$destination.log" >&2
    return 1
  fi
}

cleanup() {
  local status=$? stage
  if ! phase cleanup >/dev/null 2>&1; then status=1; fi
  if [[ "$mode" == --system-home-screen ]]; then
    for stage in seed opened cleanup; do
      if [[ -f "$data/Documents/DSHMiniAppWidget-$run-$stage.json" ]]; then
        unlink "$data/Documents/DSHMiniAppWidget-$run-$stage.json" || status=1
      fi
    done
    if xcrun simctl get_app_container "$device" "$placement_runner.xctrunner" app >/dev/null 2>&1; then
      xcrun simctl uninstall "$device" "$placement_runner.xctrunner" || status=1
    fi
  fi
  exit "$status"
}
trap cleanup EXIT

phase seed
if [[ "$mode" == --system-home-screen ]]; then
  if ! TEST_RUNNER_DSH_MINI_APP_WIDGET_NAME="$(plutil -extract name raw -o - "$artifacts/seed.json")" \
    xcodebuild "${runner_args[@]}" -only-testing:"$scheme/MiniAppWidgetHandoffTests/testInstalledHomeScreenWidgetOpensSelectedMiniApp" \
      -collect-test-diagnostics never -resultBundlePath "$artifacts/system-home-screen.xcresult" test-without-building \
      > "$artifacts/system-home-screen.log" 2>&1; then
    printf 'System widget test failed. See %s/system-home-screen.log\n' "$artifacts" >&2
    exit 1
  fi
  report opened
  printf 'Mini App opened from a system-configured home-screen widget. Reports: %s\n' "$artifacts"
  exit 0
fi
link="$(plutil -extract link raw -o - "$artifacts/seed.json")"
open_link warm
report opened
mv "$artifacts/opened.json" "$artifacts/warm-open.json"
rm -f "$data/Documents/DSHMiniAppWidget-$run-opened.json"

phase update
xcrun simctl terminate "$device" "$bundle"
open_link cold
report opened
mv "$artifacts/opened.json" "$artifacts/cold-open.json"
[[ "$(plutil -extract name raw -o - "$artifacts/cold-open.json")" == "$(plutil -extract name raw -o - "$artifacts/update.json")" ]]

phase unpin
open_link revoked
report rejected
phase cleanup
trap - EXIT
printf 'Mini App widget handoff passed. Reports: %s\n' "$artifacts"
