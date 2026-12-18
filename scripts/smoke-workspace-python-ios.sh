#!/usr/bin/env bash
set -euo pipefail
if [[ $# != 1 ]]; then
  printf 'Usage: %s <simulator-UDID|--device-build>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="$1"
run_id="$(uuidgen)"
output="$root/.artifacts/workspace-python-ios-$run_id"
mkdir -p "$output/LocalRuntime"
printf 'Workspace Python smoke artifacts: %s\n' "$output"

cp "$root/Examples/WorkspacePythonSmoke/project.yml" "$root/Examples/WorkspacePythonSmoke/WorkspacePythonSmokeApp.swift" \
  "$root/Optional/CPython/DSHWorkspacePython.swift" "$root/Optional/CPython/DSHWorkspacePythonSheet.swift" "$output/"
cp -R "$root/Package.swift" "$root/Sources" "$root/Tests" "$output/LocalRuntime/"
"$root/scripts/stage-workspace-python-ios.sh" "$output/WorkspacePython"

scheme=DSHWorkspacePythonSmoke
xcodegen generate --spec "$output/project.yml" --project "$output"
if [[ $mode == --device-build ]]; then
  destination='generic/platform=iOS'
else
  destination='generic/platform=iOS Simulator'
fi
if ! xcodebuild -project "$output/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$output/build" \
  -jobs 2 ARCHS=arm64 CODE_SIGNING_ALLOWED=NO -destination "$destination" build >"$output/build.log" 2>&1; then
  tail -n 60 "$output/build.log" >&2
  exit 1
fi
if [[ $mode == --device-build ]]; then exit 0; fi

identifier=dev.dshruntime.workspace-python-smoke
xcrun simctl bootstatus "$mode" -b
xcrun simctl install "$mode" "$output/build/Build/Products/Debug-iphonesimulator/$scheme.app"
trap 'xcrun simctl uninstall "$mode" "$identifier" >/dev/null 2>&1 || true' EXIT
SIMCTL_CHILD_DSH_WORKSPACE_PYTHON_SMOKE_ID="$run_id" xcrun simctl launch "$mode" "$identifier"
container="$(xcrun simctl get_app_container "$mode" "$identifier" data)"
report="$container/Documents/workspace-python-$run_id.json"
for ((attempt=0; attempt<90; attempt++)); do
  [[ -f "$report" ]] && break
  sleep 1
done
cp "$report" "$output/report.json"
python3 -m json.tool "$output/report.json"
[[ "$(plutil -extract passed raw -o - "$output/report.json")" == true ]]
