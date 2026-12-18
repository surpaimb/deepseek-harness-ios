#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  printf 'Usage: %s <simulator-UDID> [built-verification-app | --installed]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
project="$root/Examples/VerificationApp"
device="$1"
app="${2:-$root/.artifacts/verification-simulator/Build/Products/Debug-iphonesimulator/DSHVerification.app}"
bundle_id=dev.dshruntime.verification
run_id="$(uuidgen)"
artifacts="$root/.artifacts/verification-share-ui/$run_id"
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
[[ -f "$installed/PlugIns/DSHVerificationShareInbox.appex/Info.plist" ]]
data="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"
filename="verification-share-$run_id.txt"
source_file="$data/Documents/$filename"
mkdir -p "$data/Documents"
printf 'Share extension originals %s\n' "$run_id" > "$artifacts/$filename"
cp "$artifacts/$filename" "$source_file"

DSH_MODEL_FIXTURE_DIAGNOSTICS=1 node "$project/mock-model.mjs" 0 > "$artifacts/model.log" 2>&1 &
model_pid=$!
cleanup() {
  kill "$model_pid" >/dev/null 2>&1 || true
  wait "$model_pid" 2>/dev/null || true
  unlink "$source_file" >/dev/null 2>&1 || true
}
trap cleanup EXIT
deadline=$((SECONDS + 10))
endpoint=""
while (( SECONDS < deadline )); do
  endpoint="$(sed -n 's/^Simulator model endpoint: //p' "$artifacts/model.log")"
  if [[ -n "$endpoint" ]]; then break; fi
  sleep 1
done
[[ "$endpoint" =~ ^http://127\.0\.0\.1:[0-9]+$ ]]

test_project="$project/WidgetUITests"
xcodegen generate --spec "$test_project/project.yml" --project "$test_project" > "$artifacts/project.log"
if ! TEST_RUNNER_DSH_VERIFICATION_SHARE_MODEL="$endpoint" TEST_RUNNER_DSH_VERIFICATION_SHARE_FILE="$source_file" \
    xcodebuild -project "$test_project/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$runner" \
      -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
      -only-testing:"$scheme/VerificationShareInboxUITests/testSystemShareToConversationBotAndGroup" \
      -resultBundlePath "$artifacts/share.xcresult" CODE_SIGNING_ALLOWED=NO test > "$artifacts/test.log" 2>&1; then
  tail -n 60 "$artifacts/test.log" >&2
  printf 'Verification share results: %s\n' "$artifacts" >&2
  exit 1
fi

workspace="$data/Library/Application Support/$bundle_id/DSHWorkspaces/verification/shared"
copied="$(find "$workspace" -type f -name "$filename" -print -quit)"
[[ -n "$copied" ]]
cmp "$artifacts/$filename" "$copied"
printf 'System share, editable draft, and DSH routes passed. Reports: %s\n' "$artifacts"
