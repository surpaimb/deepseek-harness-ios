#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf 'Usage: %s [simulator-UDID|--device-build]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="${1:-}"
run_id="$(uuidgen)"
artifacts="$root/.artifacts/native-math-smoke-$run_id"
mkdir -p "$artifacts"
printf 'Native math smoke artifacts: %s\n' "$artifacts"
cp "$root/Examples/NativeMathSmoke/"{project.yml,NativeMathSmoke.swift} "$artifacts/"

scheme=DSHNativeMathSmoke
identifier=dev.dshruntime.native-math-smoke
project="$artifacts/$scheme.xcodeproj"
xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"
resolution="$project/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$resolution"
cp "$root/Optional/NativeMath/Package.resolved" "$resolution/Package.resolved"
flags=(-project "$project" -scheme "$scheme" -derivedDataPath "$artifacts/build" \
  -jobs 2 -scmProvider system -onlyUsePackageVersionsFromResolvedFile ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  CODE_SIGNING_ALLOWED=NO)
if [[ "$mode" == --device-build ]]; then
  destination='generic/platform=iOS'
  suffix=iphoneos
else
  destination='generic/platform=iOS Simulator'
  suffix=iphonesimulator
fi
if ! xcodebuild "${flags[@]}" -destination "$destination" build >"$artifacts/build.log" 2>&1; then
  tail -n 70 "$artifacts/build.log" >&2
  exit 1
fi

python3 - "$resolution/Package.resolved" <<'PY'
import json
from pathlib import Path
import sys
pins = json.loads(Path(sys.argv[1]).read_text())["pins"]
assert next(pin["state"] for pin in pins if pin["identity"] == "swiftmath") == {
    "version": "1.7.3", "revision": "fa8244ed032f4a1ade4cb0571bf87d2f1a9fd2d7",
}
PY
app="$artifacts/build/Build/Products/Debug-$suffix/$scheme.app"
[[ "$(find "$app" -name '*.otf' -type f | wc -l | tr -d '[:space:]')" == 12 ]]
test -f "$app/DSHNativeMath_DSHNativeMath.bundle/Licenses/SwiftMath-MIT.txt"
test -f "$app/DSHNativeMath_DSHNativeMath.bundle/Licenses/Font-Notices.txt"
if [[ -z "$mode" || "$mode" == --device-build ]]; then exit 0; fi

xcrun simctl bootstatus "$mode" -b
xcrun simctl install "$mode" "$app"
trap 'xcrun simctl uninstall "$mode" "$identifier" >/dev/null 2>&1 || true' EXIT
SIMCTL_CHILD_DSH_NATIVE_MATH_RUN_ID="$run_id" xcrun simctl launch "$mode" "$identifier"
container="$(xcrun simctl get_app_container "$mode" "$identifier" data)"
report="$container/Documents/native-math-$run_id.json"
for ((attempt=0; attempt<45; attempt++)); do
  [[ -f "$report" ]] && break
  sleep 1
done
test -s "$report"
cp "$report" "$artifacts/report.json"
plutil -p "$report"
[[ "$(plutil -extract passed raw -o - "$report")" == true ]]
