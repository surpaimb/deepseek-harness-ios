#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf 'Usage: %s <simulator-UDID> [--public-landmark] [--route-fixture]\n' "$0" >&2
  exit 2
}

[[ $# -ge 1 ]] || usage
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
shift
landmark=false
route=false
for option in "$@"; do
  case "$option" in
    --public-landmark) landmark=true ;;
    --route-fixture) route=true ;;
    *) usage ;;
  esac
done

example="$root/Examples/NativeMapsSmoke"
scheme=DSHNativeMapsSmoke
bundle=dev.dshruntime.maps-smoke
run_id="$(uuidgen)"
artifacts="$root/.artifacts/native-maps-smoke/$run_id"
mkdir -p "$artifacts"
xcodegen generate --spec "$example/project.yml" --project "$example"
if ! xcodebuild -project "$example/$scheme.xcodeproj" -scheme "$scheme" \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$artifacts/build" \
  -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build > "$artifacts/build.log" 2>&1; then
  tail -n 80 "$artifacts/build.log" >&2
  exit 1
fi
xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$artifacts/build/Build/Products/Debug-iphonesimulator/$scheme.app"
cleanup() { xcrun simctl uninstall "$device" "$bundle" >/dev/null 2>&1 || true; }
trap cleanup EXIT
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"

run_phase() {
  local phase="$1" report="$container/Documents/$run_id-$1.json" deadline
  xcrun simctl launch --terminate-running-process "$device" "$bundle" "$phase" "$run_id"
  deadline=$((SECONDS + 30))
  until [[ -f "$report" ]] || (( SECONDS >= deadline )); do sleep 1; done
  if [[ ! -f "$report" ]]; then
    printf 'No Maps report for %s. Artifacts: %s\n' "$phase" "$artifacts" >&2
    return 1
  fi
  cp "$report" "$artifacts/$phase.json"
  cat "$report"
  printf '\n'
  [[ "$(plutil -extract passed raw -o - "$report")" == true ]]
}

printf 'Maps reports: %s\n' "$artifacts"
run_phase validate
failed=0
if [[ "$landmark" == true ]]; then run_phase search || run_phase searchBeijing || failed=1; fi
if [[ "$route" == true ]]; then run_phase route || failed=1; fi
exit "$failed"
