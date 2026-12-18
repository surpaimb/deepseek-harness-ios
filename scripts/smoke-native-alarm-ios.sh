#!/bin/bash
set -euo pipefail

if [[ $# != 1 ]]; then
  echo "Usage: $0 <booted iOS 26 or newer simulator UDID>" >&2
  exit 2
fi
device="$1"
root="$(cd "$(dirname "$0")/.." && pwd)"
fixture="$root/Examples/AlarmSmoke"

if ! xcrun simctl list devices booted -j | python3 -c 'import json, sys
runtimes = json.load(sys.stdin)["devices"]
assert any(runtime.rsplit(".iOS-", 1)[1].split("-", 1)[0].isdigit()
           and int(runtime.rsplit(".iOS-", 1)[1].split("-", 1)[0]) >= 26
           and any(device["udid"] == sys.argv[1] for device in devices)
           for runtime, devices in runtimes.items() if ".iOS-" in runtime)
' "$device"; then
  echo "A booted iOS 26 or newer test simulator is required." >&2
  exit 2
fi

mkdir -p "$root/.artifacts"
artifacts="$(mktemp -d "$root/.artifacts/alarm-smoke-ios-XXXXXXXX")"
build_dir="${DSH_ALARM_TEST_BUILD_DIR:-$artifacts/build}"
export DSH_ALARM_TEST_SUFFIX="-$(uuidgen | tr '[:upper:]' '[:lower:]')"
bundle="dev.dshruntime.alarm-smoke$DSH_ALARM_TEST_SUFFIX"
runner="$bundle.tests.xctrunner"

cleanup() {
  local status=$? data attempt
  if data="$(xcrun simctl get_app_container "$device" "$bundle" data 2>/dev/null)"; then
    if xcrun simctl launch --terminate-running-process "$device" "$bundle" --cleanup-fixture >/dev/null 2>&1; then
      for attempt in {1..10}; do
        [[ ! -f "$data/Documents/fixture-cleanup" ]] || break
        sleep 1
      done
    fi
    if [[ ! -f "$data/Documents/fixture-cleanup" ]]; then
      echo "Could not verify that the synthetic fixture alarms were cleared." >&2
      status=1
    else
      cp "$data/Documents/fixture-cleanup" "$artifacts/fixture-cleanup.txt" || status=1
    fi
    xcrun simctl uninstall "$device" "$bundle" >/dev/null 2>&1 || status=1
  fi
  if xcrun simctl get_app_container "$device" "$runner" >/dev/null 2>&1; then
    xcrun simctl uninstall "$device" "$runner" >/dev/null 2>&1 || status=1
  fi
  exit "$status"
}
trap cleanup EXIT

echo "Alarm fixture artifacts in $artifacts"
xcodegen generate --spec "$fixture/project.yml" --project "$fixture" > "$artifacts/project.log"
if ! xcodebuild -project "$fixture/DSHAlarmSmoke.xcodeproj" -scheme DSHAlarmSmoke -configuration Debug \
  -derivedDataPath "$build_dir" -destination "id=$device" -jobs 2 -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO build-for-testing > "$artifacts/build.log" 2>&1; then
  tail -40 "$artifacts/build.log" >&2
  exit 1
fi
shopt -s nullglob
testruns=("$build_dir/Build/Products"/DSHAlarmSmoke_*.xctestrun)
if [[ ${#testruns[@]} != 1 ]]; then
  echo "Expected one AlarmKit test build." >&2
  exit 1
fi
xcodebuild -xctestrun "${testruns[0]}" -destination "id=$device" -parallel-testing-enabled NO -collect-test-diagnostics never \
  -resultBundlePath "$artifacts/alarm.xcresult" test-without-building > "$artifacts/test.log" 2>&1
echo "AlarmKit authorization, schedules, workspace ownership, relaunch and cancellation passed."
