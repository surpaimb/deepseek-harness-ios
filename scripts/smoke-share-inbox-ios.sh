#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || ( "$1" == --build-only && $# -ne 1 ) ]]; then
  printf 'Usage: %s <simulator-UDID> [built-app | --system-sheet] | --build-only\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
app="${2:-}"
scheme=DSHShareInboxSmoke
bundle_id=dev.dshruntime.share-inbox-smoke
group_id=group.dev.dshruntime.share-inbox-smoke
run_id="$(uuidgen)"
artifacts="$root/.artifacts/share-inbox-smoke-$run_id"
mkdir -p "$artifacts"

if [[ -z "$app" || "$app" == --system-sheet ]]; then
  cp "$root/Examples/ShareInboxSmoke/"{project.yml,ShareGroup.entitlements,ShareInboxApp.swift,ShareSampleConfiguration.swift,ShareViewController.swift} "$artifacts/"
  cp -R "$root/Examples/ShareInboxSmoke/Tests" "$artifacts/Tests"
  xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"
fi

if [[ "$app" == --system-sheet ]]; then
  xcrun simctl bootstatus "$device" -b
  if ! xcodebuild -project "$artifacts/$scheme.xcodeproj" -scheme "$scheme" \
    -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$artifacts/build" \
    -resultBundlePath "$artifacts/ShareSheet.xcresult" -parallel-testing-enabled NO \
    -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- test > "$artifacts/system-sheet.log" 2>&1; then
    tail -n 70 "$artifacts/system-sheet.log" >&2
    printf 'Share sheet result: %s\n' "$artifacts/ShareSheet.xcresult" >&2
    exit 1
  fi
  printf 'System share sheet checks passed. Results: %s\n' "$artifacts/ShareSheet.xcresult"
  exit 0
fi

if [[ -z "$app" ]]; then
  if ! xcodebuild -project "$artifacts/$scheme.xcodeproj" -scheme "$scheme" \
    -destination 'generic/platform=iOS Simulator' -derivedDataPath "$artifacts/build" \
    -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGN_IDENTITY=- build > "$artifacts/build.log" 2>&1; then
    tail -n 90 "$artifacts/build.log" >&2
    exit 1
  fi
  app="$artifacts/build/Build/Products/Debug-iphonesimulator/$scheme.app"
fi

appex="$app/PlugIns/DSHShareInboxExtension.appex"
[[ -d "$appex" ]]
for bundle in "$app" "$appex"; do
  if codesign -d --entitlements :- "$bundle" 2>/dev/null | \
    plutil -extract 'com\.apple\.security\.application-groups.0' raw -o - - 2>/dev/null | /usr/bin/grep -Fxq "$group_id"; then
    continue
  fi
  binary="$(plutil -extract CFBundleExecutable raw -o - "$bundle/Info.plist")"
  # Xcode also embeds simulated entitlements as a Mach-O section for simulator-only signing.
  xcrun otool -arch arm64 -s __TEXT __entitlements "$bundle/$binary" | python3 -c '
import plistlib
import sys

lines = sys.stdin.read().splitlines()[2:]
entitlements = b"".join(bytes.fromhex(word)[::-1] for line in lines for word in line.split()[1:])
assert sys.argv[1] in plistlib.loads(entitlements.rstrip(b"\0"))["com.apple.security.application-groups"]
' "$group_id"
done
printf 'Share Inbox sample app: %s\n' "$app"
if [[ "$device" == --build-only ]]; then exit 0; fi

xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$app"
trap 'xcrun simctl uninstall "$device" "$bundle_id" >/dev/null 2>&1 || true' EXIT
xcrun simctl get_app_container "$device" "$bundle_id" "$group_id" > "$artifacts/group-container.txt"
container="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"
xcrun simctl launch --terminate-running-process "$device" "$bundle_id" --share-smoke "$run_id"
report="$container/Documents/$run_id.json"
deadline=$((SECONDS + 45))
until [[ -f "$report" ]] || (( SECONDS >= deadline )); do sleep 1; done
if [[ ! -f "$report" ]]; then
  printf 'No Share Inbox report. Logs: %s\n' "$artifacts" >&2
  exit 1
fi
cp "$report" "$artifacts/report.json"
cat "$artifacts/report.json"
printf '\n'
[[ "$(plutil -extract passed raw -o - "$report")" == true ]]
printf 'Share Inbox capture and workspace copy checks passed. Reports: %s\n' "$artifacts"
