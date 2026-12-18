#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 2 || ( $# == 2 && ( -z "$1" || "$2" != --control-center ) ) ]]; then
  printf 'Usage: %s [simulator-UDID [--control-center]]\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="${1:-}"
mode="${2:-}"
scheme=DSHSessionProgressSmoke
bundle_id=dev.dshruntime.progress
run_id="$(uuidgen)"
artifacts="$root/.artifacts/session-progress-$run_id"
mkdir -p "$artifacts"
printf 'Session progress artifacts: %s\n' "$artifacts"
cp -R "$root/Examples/SessionProgressSmoke/." "$artifacts/"
xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"

build_flags=(-project "$artifacts/$scheme.xcodeproj" -scheme "$scheme"
  -derivedDataPath "${DSH_PROGRESS_TEST_BUILD_DIR:-$artifacts/build}" -jobs 2
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES ARCHS=arm64 ONLY_ACTIVE_ARCH=YES)
if [[ -z "$device" ]]; then
  if ! xcodebuild "${build_flags[@]}" -destination 'generic/platform=iOS Simulator' build > "$artifacts/build.log" 2>&1; then
    tail -n 70 "$artifacts/build.log" >&2
    exit 1
  fi
  printf 'Simulator build: %s\n' "$artifacts/build/Build/Products/Debug-iphonesimulator/$scheme.app"
  exit 0
fi

xcrun simctl bootstatus "$device" -b
runner_id="$bundle_id.tests.xctrunner"
for fixture in "$bundle_id" "$runner_id"; do
  if xcrun simctl get_app_container "$device" "$fixture" app >/dev/null 2>&1; then
    printf 'An existing %s is installed. Choose a test simulator without the progress fixture.\n' "$fixture" >&2
    exit 2
  fi
done
cleanup() {
  local status=$? fixture
  for fixture in "$runner_id" "$bundle_id"; do
    if xcrun simctl get_app_container "$device" "$fixture" app >/dev/null 2>&1; then
      xcrun simctl uninstall "$device" "$fixture" >> "$artifacts/cleanup.log" 2>&1 || status=1
    fi
  done
  exit "$status"
}
trap cleanup EXIT

if [[ "$mode" == --control-center ]]; then
  control_build_dir="${DSH_PROGRESS_TEST_BUILD_DIR:-$artifacts/build}"
  simulator=(-destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO)
  if ! xcodebuild "${build_flags[@]}" "${simulator[@]}" build-for-testing > "$artifacts/build.log" 2>&1; then
    tail -n 70 "$artifacts/build.log" >&2
    exit 1
  fi
  app="$control_build_dir/Build/Products/Debug-iphonesimulator/$scheme.app"
  widget="$app/PlugIns/DSHProgressWidgets.appex"
  codesign --verify --strict --verbose=2 "$app" "$widget" > "$artifacts/signature.log" 2>&1
  [[ -d "$app/Metadata.appintents" && -d "$widget/Metadata.appintents" ]]
  shopt -s nullglob
  testruns=("$control_build_dir/Build/Products"/"$scheme"_*.xctestrun)
  [[ ${#testruns[@]} == 1 ]]
  if ! TEST_RUNNER_DSH_PROGRESS_CONTROL_CENTER_TEST=1 xcodebuild -xctestrun "${testruns[0]}" "${simulator[@]}" \
    -only-testing:SessionProgressTests/SessionProgressTests/testControlCenterOpensCurrentSession \
    -collect-test-diagnostics never -resultBundlePath "$artifacts/ControlCenter.xcresult" test-without-building \
    > "$artifacts/control-center.log" 2>&1; then
    printf 'Control Center fixture failed. See %s/control-center.log\n' "$artifacts" >&2
    exit 1
  fi
  printf 'Control Center installed, opened, and removed the session control. Results: %s\n' "$artifacts"
  exit 0
fi

if ! TEST_RUNNER_DSH_PROGRESS_RUN_ID="$run_id" xcodebuild "${build_flags[@]}" \
  -destination "platform=iOS Simulator,id=$device" -parallel-testing-enabled NO \
  -only-testing:SessionProgressTests/SessionProgressTests/testProgressAndWarmAndColdDeepLinks \
  -resultBundlePath "$artifacts/SessionProgress.xcresult" test > "$artifacts/test.log" 2>&1; then
  tail -n 70 "$artifacts/test.log" >&2
  exit 1
fi

container="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"
report="$container/Documents/DSHProgress-$run_id.json"
cp "$report" "$artifacts/report.json"
plutil -p "$artifacts/report.json"
for check in validRoute rejectExtraURLArguments storedRunning storedReview storedCompleted storedInterrupted clearedSnapshot systemRoute coldSystemRoute; do
  [[ "$(plutil -extract "$check" raw -o - "$report")" == true ]]
done
if [[ "$(plutil -extract controlSupported raw -o - "$report" 2>/dev/null || true)" == true ]]; then
  for check in controlNoSession controlIntentRoute; do
    [[ "$(plutil -extract "$check" raw -o - "$report")" == true ]]
  done
fi
if [[ "$(plutil -extract activitiesEnabled raw -o - "$report")" == true ]]; then
  for check in activityStarted activityReview activityEnd; do
    [[ "$(plutil -extract "$check" raw -o - "$report")" == true ]]
  done
fi
