#!/bin/bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || ( $# == 2 && "$2" != --linker-adhoc ) ]]; then
  echo "Usage: $0 <booted iPhone simulator UDID> [--linker-adhoc]" >&2
  exit 2
fi
device="$1"
mode="${2:-}"
root="$(cd "$(dirname "$0")/.." && pwd)"
fixture="$root/Examples/MiniAppShortcutsSmoke"
control="dev.dshruntime.shortcut-control"
runner="dev.dshruntime.mini-app-shortcuts-smoke.xctrunner"

xcrun simctl get_app_container "$device" com.apple.shortcuts app >/dev/null
for app in "$control" "$runner"; do
  if xcrun simctl get_app_container "$device" "$app" app >/dev/null 2>&1; then
    echo "An existing $app test fixture is installed. Choose a different test simulator." >&2
    exit 2
  fi
done

mkdir -p "$root/.artifacts"
artifacts="$(mktemp -d "$root/.artifacts/mini-app-shortcuts-control-XXXXXXXX")"
build_dir="${DSH_SHORTCUTS_TEST_BUILD_DIR:-$artifacts/build}"
echo "Shortcuts control artifacts in $artifacts"

cleanup() {
  local status=$? app
  for app in "$runner" "$control"; do
    if xcrun simctl get_app_container "$device" "$app" app >/dev/null 2>&1; then
      xcrun simctl uninstall "$device" "$app" || status=1
    fi
  done
  exit "$status"
}
trap cleanup EXIT

xcodegen generate --spec "$fixture/control-project.yml" --project "$fixture" > "$artifacts/project.log"
xcodegen generate --spec "$fixture/project.yml" --project "$fixture" >> "$artifacts/project.log"
build=(xcodebuild -configuration Debug -derivedDataPath "$build_dir" -destination "id=$device" -jobs 2)
control_products="$build_dir/Build/Products/Debug-iphonesimulator"
control_signing=(CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_IDENTITY=- AD_HOC_CODE_SIGNING_ALLOWED=YES)
if [[ "$mode" == --linker-adhoc ]]; then
  control_products="$artifacts/LinkerAdhocProducts"
  control_signing=(CODE_SIGNING_ALLOWED=NO "CONFIGURATION_BUILD_DIR=$control_products")
fi
"${build[@]}" -project "$fixture/DSHShortcutControl.xcodeproj" -scheme DSHShortcutControl \
  ENABLE_DEBUG_DYLIB=NO "${control_signing[@]}" build > "$artifacts/build.log" 2>&1
control_app="$control_products/DSHShortcutControl.app"
if [[ "$mode" == --linker-adhoc ]]; then
  test ! -d "$control_app/_CodeSignature"
else
  codesign --verify --strict "$control_app"
fi
codesign -dvv "$control_app" 2>&1 | awk '/^(Identifier=|Signature=|TeamIdentifier=|Sealed Resources)/' > "$artifacts/signature.log"
"${build[@]}" -project "$fixture/DSHMiniAppShortcutsSmoke.xcodeproj" -scheme DSHMiniAppShortcutsSmoke \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO build-for-testing > "$artifacts/runner.log" 2>&1

shopt -s nullglob
testruns=("$build_dir/Build/Products"/DSHMiniAppShortcutsSmoke_*.xctestrun)
[[ ${#testruns[@]} == 1 ]]
xcrun simctl install "$device" "$control_app"
start="$(date '+%Y-%m-%d %H:%M:%S')"
status=0
xcodebuild -xctestrun "${testruns[0]}" -destination "id=$device" -parallel-testing-enabled NO \
  -only-testing:DSHMiniAppShortcutsSmoke/MiniAppShortcutsSmokeTests/testSystemRunsIndependentShortcutControl \
  -collect-test-diagnostics never \
  -resultBundlePath "$artifacts/control.xcresult" test-without-building > "$artifacts/test.log" 2>&1 || status=$?
if [[ "$status" != 0 ]]; then
  xcrun simctl spawn "$device" log show --start "$start" --style compact \
    --predicate '(process == "linkd" OR process == "Shortcuts") AND (eventMessage CONTAINS "DSHShortcutControl" OR eventMessage CONTAINS "LNActionForAutoShortcutPhraseFetchError")' \
    > "$artifacts/shortcuts-diagnostic.log" 2>&1 || true
fi
exit "$status"
