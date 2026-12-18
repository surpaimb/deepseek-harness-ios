#!/bin/bash
set -euo pipefail

if [[ $# != 1 ]]; then
  echo "Usage: $0 <booted iPhone or iPad simulator UDID>" >&2
  exit 2
fi
device="$1"
root="$(cd "$(dirname "$0")/.." && pwd)"
fixture="$root/Examples/WorkspaceFilesSmoke"
mkdir -p "$root/.artifacts"
artifacts="$(mktemp -d "$root/.artifacts/workspace-files-ios-XXXXXXXX")"
provider="dev.dshruntime.workspace-files-provider"
host="dev.dshruntime.workspace-files-smoke"
runner="dev.dshruntime.workspace-files-smoke.tests.xctrunner"

if ! xcrun simctl list devices booted -j | python3 -c 'import json, sys
assert any(device["udid"] == sys.argv[1] for devices in json.load(sys.stdin)["devices"].values() for device in devices)
' "$device"; then
  echo "A booted test simulator is required." >&2
  exit 2
fi

for app in "$host" "$provider" "$runner"; do
  if xcrun simctl get_app_container "$device" "$app" >/dev/null 2>&1; then
    echo "Remove the existing $app test fixture or choose another simulator." >&2
    exit 2
  fi
done
trap 'for app in "$host" "$provider" "$runner"; do xcrun simctl uninstall "$device" "$app" >/dev/null 2>&1 || true; done' EXIT

echo "Files fixture artifacts in $artifacts"
xcodegen generate --spec "$fixture/project.yml" --project "$fixture" > "$artifacts/project.log"
build=(xcodebuild -project "$fixture/DSHWorkspaceFilesSmoke.xcodeproj" -scheme DSHWorkspaceFilesSmoke
       -configuration Debug -derivedDataPath "$artifacts/build" -destination "id=$device"
       -jobs 2 -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO)
"${build[@]}" build-for-testing > "$artifacts/build.log" 2>&1
xcrun simctl install "$device" "$artifacts/build/Build/Products/Debug-iphonesimulator/DSHFilesProviderSmoke.app"
"${build[@]}" -resultBundlePath "$artifacts/picker.xcresult" test-without-building > "$artifacts/picker.log" 2>&1

provider_data="$(xcrun simctl get_app_container "$device" "$provider" data)"
printf '%s' 'synthetic outgoing payload' > "$artifacts/expected-export.txt"
shopt -s nullglob
exports=()
for candidate in "$provider_data/Documents/DSH Outbox/outgoing-dsh.txt" "$provider_data/Documents"/dsh*-outbox/outgoing-dsh.txt; do
  if [[ -f "$candidate" ]]; then exports+=("$candidate"); fi
done
if [[ ${#exports[@]} != 1 ]]; then
  echo "Expected one exported file in the test provider's outbox." >&2
  exit 1
fi
cmp "$artifacts/expected-export.txt" "${exports[0]}"
echo "System Files picker passed. Exported payload matched the synthetic fixture byte for byte."
