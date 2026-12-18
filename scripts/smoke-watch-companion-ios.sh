#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s --build-only | --unpaired <booted iPhone UDID> | --paired <booted iPhone UDID> <booted Watch UDID>\n' "$0" >&2
  exit 2
}

mode="${1:-}"
case "$mode" in
  --build-only) [[ $# -eq 1 ]] || usage ;;
  --unpaired) [[ $# -eq 2 ]] || usage ;;
  --paired) [[ $# -eq 3 ]] || usage ;;
  *) usage ;;
esac

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
phone_udid="${2:-}"
watch_udid="${3:-}"
phone_id=dev.dshruntime.watchsmoke
watch_id=dev.dshruntime.watchsmoke.watchkitapp
cached_build="$root/.artifacts/watch-companion-example/build"
build="${DSH_WATCH_SMOKE_BUILD_DIR:-$cached_build}"
artifacts="$root/.artifacts/watch-companion-smoke-$(uuidgen)"

if [[ "$mode" != --build-only ]]; then
  python3 - "$mode" "$phone_udid" "$watch_udid" <<'PY'
import json
import subprocess
import sys

mode, phone, watch = sys.argv[1:]

def listing(kind):
    return json.loads(subprocess.check_output(["xcrun", "simctl", "list", "-j", kind]))[kind]

devices = listing("devices")

def require_device(udid, runtime, device_type):
    if not any(
        f".SimRuntime.{runtime}-" in name and device.get("isAvailable") and device.get("state") == "Booted"
        and device.get("udid", "").upper() == udid.upper()
        and f".SimDeviceType.{device_type}" in device.get("deviceTypeIdentifier", "")
        for name, entries in devices.items() for device in entries
    ):
        sys.exit(f"Select a booted, available {device_type} simulator from {runtime}.")

require_device(phone, "iOS", "iPhone")
if mode == "--paired":
    if not any(".SimRuntime.watchOS-" in runtime["identifier"] and runtime.get("isAvailable")
               for runtime in listing("runtimes")):
        sys.exit("Install a compatible watchOS simulator runtime in Xcode before running the paired test.")
    require_device(watch, "watchOS", "Apple-Watch")
pairs = listing("pairs").values()
phone_pairs = [pair for pair in pairs if pair.get("phone", {}).get("udid", "").upper() == phone.upper()]
if mode == "--paired" and not any(pair.get("watch", {}).get("udid", "").upper() == watch.upper() for pair in phone_pairs):
    sys.exit("Pair the chosen Apple Watch and iPhone simulators in Xcode before running the paired test.")
if mode == "--unpaired" and phone_pairs:
    sys.exit("The chosen iPhone must have no Apple Watch simulator pair for the unpaired test.")
PY

  require_absent() {
    if xcrun simctl get_app_container "$1" "$2" app >/dev/null 2>&1; then
      printf 'Remove the existing sample explicitly or select a tester-owned simulator without %s installed.\n' "$2" >&2
      exit 2
    fi
  }
  require_absent "$phone_udid" "$phone_id"
  if [[ -n "$watch_udid" ]]; then require_absent "$watch_udid" "$watch_id"; fi
fi

mkdir -p "$artifacts"
printf 'Watch companion artifacts: %s\n' "$artifacts"
cp -R "$root/Examples/WatchCompanionSmoke/"{Phone,Watch,Shared,project.yml} "$artifacts/"
xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"
if ! xcodebuild -project "$artifacts/DSHWatchCompanionSmoke.xcodeproj" -scheme DSHWatchPhoneSmoke \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$build" -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES ENABLE_DEBUG_DYLIB=NO COMPILER_INDEX_STORE_ENABLE=NO \
  build > "$artifacts/build.log" 2>&1; then
  tail -n 80 "$artifacts/build.log" >&2
  exit 1
fi

phone_app="$build/Build/Products/Debug-iphonesimulator/DSHWatchPhoneSmoke.app"
watch_app="$phone_app/PlugIns/DSHWatchAppSmoke.app"
require_bundle_value() {
  local actual
  actual="$(plutil -extract "$2" raw -o - "$1/Info.plist")"
  if [[ "$actual" != "$3" ]]; then
    printf 'Expected %s=%s in %s, found %s.\n' "$2" "$3" "$1" "$actual" >&2
    return 1
  fi
}
{
  require_bundle_value "$phone_app" CFBundleIdentifier "$phone_id"
  require_bundle_value "$phone_app" DTPlatformName iphonesimulator
  require_bundle_value "$watch_app" CFBundleIdentifier "$watch_id"
  require_bundle_value "$watch_app" DTPlatformName watchsimulator
  require_bundle_value "$watch_app" WKCompanionAppBundleIdentifier "$phone_id"
  codesign --verify --strict --verbose "$phone_app"
  codesign --verify --strict --verbose "$watch_app"
  xcrun vtool -arch arm64 -show-build "$phone_app/DSHWatchPhoneSmoke"
  xcrun vtool -arch arm64 -show-build "$watch_app/DSHWatchAppSmoke"
} 2>&1 | tee "$artifacts/bundle-verification.log"
[[ "$mode" != --build-only ]] || exit 0

cleanup() {
  if [[ -n "$watch_udid" ]]; then xcrun simctl uninstall "$watch_udid" "$watch_id" >/dev/null 2>&1 || true; fi
  xcrun simctl uninstall "$phone_udid" "$phone_id" >/dev/null 2>&1 || true
}
trap cleanup EXIT

xcrun simctl install "$phone_udid" "$phone_app"
phone_data="$(xcrun simctl get_app_container "$phone_udid" "$phone_id" data)"
watch_data=""
if [[ -n "$watch_udid" ]]; then
  if ! xcrun simctl get_app_container "$watch_udid" "$watch_id" app >/dev/null 2>&1; then
    xcrun simctl install "$watch_udid" "$watch_app"
  fi
  watch_data="$(xcrun simctl get_app_container "$watch_udid" "$watch_id" data)"
fi

report_for() {
  local path="$1" copy="$2" deadline="$3"
  until [[ -f "$path" ]] || (( SECONDS >= deadline )); do sleep 1; done
  if [[ ! -f "$path" ]]; then
    printf 'No report was written for %s.\n' "$copy" >&2
    return 1
  fi
  cp "$path" "$artifacts/$copy"
  cat "$artifacts/$copy"
  printf '\n'
}

run_case() {
  local choice="$1" id deadline file
  id="$(uuidgen)"
  file="Documents/DSHWatchSmoke-$id.json"
  if [[ -n "$watch_data" ]]; then
    xcrun simctl launch --terminate-running-process "$watch_udid" "$watch_id" --dsh-watch-smoke "$id" "$choice"
  fi
  xcrun simctl launch --terminate-running-process "$phone_udid" "$phone_id" --dsh-watch-smoke "$id" "$choice"
  deadline=$((SECONDS + 75))
  report_for "$phone_data/$file" "phone-$choice.json" "$deadline"
  if [[ -n "$watch_data" ]]; then report_for "$watch_data/$file" "watch-$choice.json" "$deadline"; fi
  python3 - "$artifacts" "$choice" "$id" <<'PY'
import json
from pathlib import Path
import sys
from uuid import UUID

out, mode, run = sys.argv[1:]

def require_report(device, checks):
    report = json.loads((Path(out) / f"{device}-{mode}.json").read_text())
    if (report.get("passed") is not True or report.get("run") != run or report.get("mode") != mode
            or report.get("checks") != dict.fromkeys(checks, True)):
        sys.exit(f"{device} did not pass {mode}.")
    return report

if mode == "unpaired":
    require_report("phone", ["unpaired", "blockedProgress", "blockedApproval"])
else:
    phone = require_report("phone", ["pairedAndReachable", "matchedDecision", "terminalProgressPublished"])
    watch = require_report("watch", ["pairedAndReachable", "progressReceived", "acceptedReceipt", "terminalProgressReceived"])
    if UUID(phone["approval"]) != UUID(watch["approval"]):
        sys.exit("iPhone and Watch reports refer to different approvals.")
PY
}

if [[ "$mode" == --unpaired ]]; then
  run_case unpaired
else
  run_case allowOnce
  run_case deny
fi
printf 'Watch companion %s passed.\n' "${mode#--}"
