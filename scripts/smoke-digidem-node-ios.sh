#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -ne 2 ]]; then
  printf 'Usage: %s <booted-arm64-simulator-UDID> <staged-Digidem-release-directory>\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
release="$(cd "$2" && pwd)"
engine="$root/engine/main.mjs"
test -d "$root/engine/node_modules"
xcrun simctl list devices booted -j | python3 -c 'import json,sys
assert any(record["udid"] == sys.argv[1] for records in json.load(sys.stdin)["devices"].values() for record in records)' "$device"
python3 - "$release" <<'PY'
from pathlib import Path
import hashlib, sys
root = Path(sys.argv[1]) / 'NodeMobile.xcframework'
for identifier, expected in (
    ('ios-arm64', '5093375239cf3866725be9ce5aaa84bfd104fe3378ead52bdc94085e3e512ceb'),
    ('ios-arm64-simulator', '50c4eda605b6db1c9b13b3acf6015b2a860308341f2824de87bfdad14d723255'),
):
    with (root / identifier / 'NodeMobile.framework/NodeMobile').open('rb') as binary:
        if hashlib.file_digest(binary, 'sha256').hexdigest() != expected:
            raise SystemExit('The staged framework does not match the pinned full Digidem iOS release.')
PY

mkdir -p "$root/.artifacts"
out="$(mktemp -d "$root/.artifacts/digidem-node-ios-smoke.XXXXXX")"
echo "Digidem iOS profile artifacts: $out"
app="$out/DigidemNodeSmoke.app"
bundle="dev.dshruntime.digidem-node-smoke.$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$app/Frameworks"
simulator="$release/NodeMobile.xcframework/ios-arm64-simulator"
hardware="$release/NodeMobile.xcframework/ios-arm64"
cp -cR "$simulator/NodeMobile.framework" "$app/Frameworks/"

compile() {
  local platform="$1" target="$2" framework="$3" output="$4" sdk
  sdk="$(xcrun --sdk "$platform" --show-sdk-path)"
  xcrun --sdk "$platform" swiftc -parse-as-library -swift-version 6 -target "$target" -sdk "$sdk" \
    -import-objc-header "$root/Examples/VerificationApp/App/NodeBridge.h" \
    "$root/Sources/DSHRuntime/"{DSHACPConnection,DSHClient,DSHDeepSeekHistory,DSHEmbeddedRuntime,DSHHostTools,DSHMessage}.swift \
    "$root/Examples/DigidemNodeSmoke/Probe.swift" -F "$framework" -framework NodeMobile \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks -o "$output"
  xcrun vtool -show-build "$output" >"$out/$platform-link.txt"
}
compile iphonesimulator arm64-apple-ios17.0-simulator "$simulator" "$app/DigidemNodeSmoke"
compile iphoneos arm64-apple-ios17.0 "$hardware" "$out/iphoneos-link"

cat >"$app/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>DigidemNodeSmoke</string>
<key>CFBundleDisplayName</key><string>Digidem Node Profile Smoke</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>LSRequiresIPhoneOS</key><true/>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UILaunchScreen</key><dict/>
</dict></plist>
EOF
codesign --force --sign - --timestamp=none "$app"

installed=false
cleanup() {
  local result=$?
  if $installed; then
    xcrun simctl terminate "$device" "$bundle" >>"$out/cleanup.log" 2>&1 || true
    xcrun simctl uninstall "$device" "$bundle" >>"$out/cleanup.log" 2>&1 || result=1
  fi
  exit "$result"
}
trap cleanup EXIT
xcrun simctl install "$device" "$app"
installed=true
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
for phase in default opt-in; do
  SIMCTL_CHILD_DSH_DIGIDEM_PROBE_ENGINE="$engine" SIMCTL_CHILD_DSH_DIGIDEM_PROBE_MODE="$phase" \
    xcrun simctl launch --terminate-running-process "$device" "$bundle"
  report="$container/Documents/$phase.json"
  for attempt in {1..50}; do
    [[ -s "$report" ]] && break
    sleep 1
  done
  cp "$report" "$out/$phase.json"
  python3 - "$out/$phase.json" "$phase" <<'PY'
import json, sys
from pathlib import Path
report = json.loads(Path(sys.argv[1]).read_text())
print(json.dumps(report, sort_keys=True))
assert report.get('passed') is True, report.get('failedStep')
if sys.argv[2] == 'default':
    assert report.get('defaultRejectedDigidem') is True
else:
    assert report.get('runtime', {}).get('mobileVersion') == '24.20.0-0' and report.get('scopedSessionReopened') is True
PY
done
