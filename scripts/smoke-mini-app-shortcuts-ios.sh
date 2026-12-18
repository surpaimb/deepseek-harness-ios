#!/bin/bash
set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 || ( $# == 3 && "$3" != --discovery-only && "$3" != --sign-simulator-clone ) ]]; then
  echo "Usage: $0 <booted iPhone simulator UDID> <Debug DSHVerification.app|--installed> [--discovery-only|--sign-simulator-clone]" >&2
  exit 2
fi
device="$1"
app="$2"
mode="${3:-}"
root="$(cd "$(dirname "$0")/.." && pwd)"
fixture="$root/Examples/MiniAppShortcutsSmoke"
bundle="dev.dshruntime.verification"
runner="dev.dshruntime.mini-app-shortcuts-smoke.xctrunner"
run="$(uuidgen)"
use_installed=false
if [[ "$app" == --installed ]]; then
  if [[ "$mode" == --sign-simulator-clone ]]; then
    echo "Select a built simulator app to sign a separate clone." >&2
    exit 2
  fi
  use_installed=true
  app="$(xcrun simctl get_app_container "$device" "$bundle" app)"
fi

if [[ "$(plutil -extract CFBundleIdentifier raw -o - "$app/Info.plist")" != "$bundle" ]]; then
  echo "A Debug DSHVerification.app simulator product is required." >&2
  exit 2
fi
if ! xcrun simctl list devices booted -j | python3 -c 'import json, sys
assert any(record["udid"] == sys.argv[1] for group in json.load(sys.stdin)["devices"].values() for record in group)
' "$device"; then
  echo "A booted test simulator is required." >&2
  exit 2
fi
if xcrun simctl get_app_container "$device" "$runner" >/dev/null 2>&1; then
  echo "Remove the existing Shortcuts test runner or choose another simulator." >&2
  exit 2
fi

mkdir -p "$root/.artifacts"
artifacts="$(mktemp -d "$root/.artifacts/mini-app-shortcuts-ios-XXXXXXXX")"
build_dir="${DSH_SHORTCUTS_TEST_BUILD_DIR:-$artifacts/build}"
echo "Shortcuts fixture artifacts in $artifacts"
if [[ "$mode" == --sign-simulator-clone ]]; then
  verification_project="$root/Examples/VerificationApp"
  signed_app="$artifacts/Signed/DSHVerification.app"
  mkdir -p "$artifacts/Signed"
  shasum -a 256 "$app/DSHVerification" > "$artifacts/source-executable.sha256"
  cp -cR "$app" "$signed_app"
  codesign --force --sign - --timestamp=none --entitlements "$verification_project/MiniAppWidget/Widget.entitlements" \
    "$signed_app/PlugIns/DSHMiniAppWidget.appex"
  codesign --force --sign - --timestamp=none --entitlements "$verification_project/ShareInboxExtension/Share.entitlements" \
    "$signed_app/PlugIns/DSHVerificationShareInbox.appex"
  codesign --force --sign - --timestamp=none --entitlements "$verification_project/MiniAppWidgetShared/Host.entitlements" "$signed_app"
  codesign --verify --verbose=2 "$signed_app" 2> "$artifacts/signature-verification.log"
  shasum -a 256 -c "$artifacts/source-executable.sha256" > "$artifacts/source-unchanged.log"
  codesign -dvv "$signed_app" 2>&1 | awk '/^(Identifier=|Signature=|TeamIdentifier=|Sealed Resources)/' > "$artifacts/signature.log"
  app="$signed_app"
fi
installed_here=false
if [[ "$use_installed" == true ]]; then
  echo "Using the installed verification app"
elif installed_app="$(xcrun simctl get_app_container "$device" "$bundle" app 2>/dev/null)"; then
  if ! cmp -s "$app/DSHVerification" "$installed_app/DSHVerification"; then
    xcrun simctl install "$device" "$app"
  fi
else
  xcrun simctl install "$device" "$app"
  installed_here=true
fi
data="$(xcrun simctl get_app_container "$device" "$bundle" data)"

collect() {
  local stage="$1" entry="$2" attempt
  for attempt in {1..30}; do
    if [[ -f "$entry" ]]; then
      cp "$entry" "$artifacts/$stage.json" || return 1
      unlink "$entry" || return 1
      [[ "$(plutil -extract passed raw -o - "$artifacts/$stage.json")" == true ]]
      return $?
    fi
    sleep 1
  done
  echo "No Shortcuts fixture report for $stage." >&2
  return 1
}

phase() {
  local stage="$1"
  xcrun simctl launch --terminate-running-process "$device" "$bundle" --dsh-mini-app-shortcuts-smoke "$stage" "$run" \
    > "$artifacts/$stage-launch.log" || return 1
  collect "$stage" "$data/Documents/DSHMiniAppShortcuts-$run-$stage.json"
}

cleanup() {
  local status=$?
  if ! phase cleanup; then status=1; fi
  if xcrun simctl get_app_container "$device" "$runner" >/dev/null 2>&1; then
    xcrun simctl uninstall "$device" "$runner" || status=1
  fi
  if [[ "$installed_here" == true ]]; then xcrun simctl uninstall "$device" "$bundle" || status=1; fi
  exit "$status"
}
trap cleanup EXIT

xcrun simctl launch --terminate-running-process "$device" "$bundle" --dsh-intents-smoke "$run" > "$artifacts/route-launch.log"
collect route "$data/Documents/DSHIntents-$run.json"
phase seed
export TEST_RUNNER_DSH_MINI_APP_SHORTCUT_NAME="$(plutil -extract name raw -o - "$artifacts/seed.json")"
xcodegen generate --spec "$fixture/project.yml" --project "$fixture" > "$artifacts/project.log"
xcodebuild -project "$fixture/DSHMiniAppShortcutsSmoke.xcodeproj" -scheme DSHMiniAppShortcutsSmoke \
  -configuration Debug -derivedDataPath "$build_dir" -destination "id=$device" -jobs 2 \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO build-for-testing > "$artifacts/build.log" 2>&1
shopt -s nullglob
testruns=("$build_dir/Build/Products"/DSHMiniAppShortcutsSmoke_*.xctestrun)
[[ ${#testruns[@]} == 1 ]]
test_method=testSystemShortcutsOpensOfflineMiniApp
if [[ "$mode" == --discovery-only ]]; then test_method=testSystemDiscoversMiniAppShortcut; fi
xcodebuild -xctestrun "${testruns[0]}" -destination "id=$device" -parallel-testing-enabled NO \
  "-only-testing:DSHMiniAppShortcutsSmoke/MiniAppShortcutsSmokeTests/$test_method" \
  -collect-test-diagnostics never \
  -resultBundlePath "$artifacts/system-shortcuts.xcresult" test-without-building > "$artifacts/test.log" 2>&1
if [[ "$mode" == --discovery-only ]]; then
  echo "Apple Shortcuts discovered Open Mini App. The in-app intent opened and rendered the offline fixture."
else
  echo "Apple Shortcuts launched the DSH verification app and rendered the selected offline Mini App."
fi
