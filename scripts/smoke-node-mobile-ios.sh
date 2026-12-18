#!/bin/bash
set -euo pipefail
umask 077
if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <prepared-sdk-directory> <booted-simulator-UDID> [additional-simulator-UDID ...]" >&2
  exit 2
fi
root=$(cd "$(dirname "$0")/.." && pwd)
d="$root/Examples/NodeMobileSmoke"
sdk="$(cd "$1" && pwd)"
shift
framework="$sdk/NodeMobile.xcframework"
mkdir -p "$root/.artifacts"
out="$(mktemp -d "$root/.artifacts/node-mobile-smoke.XXXXXXXX")"
echo "NodeMobile probe reports: $out"
app="$out/Probe.app"
bundle="dev.dshruntime.nodeprobe.$(uuidgen |tr '[:upper:]' '[:lower:]')"
mkdir -p "$app/Frameworks"
cp "$d/probe.cjs" "$app/"
cp -R "$framework/ios-arm64-simulator/NodeMobile.framework" "$app/Frameworks/"
for platform in iphonesimulator iphoneos; do
  target=arm64-apple-ios17.0
  suffix=''
  dest="$out/device-link"
  if [[ "$platform" == iphonesimulator ]]; then
    suffix=-simulator
    target+=-simulator
    dest="$app/Probe"
  fi
  lib="$framework/ios-arm64$suffix"
  xcrun --sdk "$platform" swiftc -parse-as-library -module-name Probe -swift-version 6 \
    -target "$target" -sdk "$(xcrun --sdk "$platform" --show-sdk-path)" \
    -import-objc-header "$lib/NodeMobile.framework/Headers/NodeMobile.h" "$d/Probe.swift" \
    -F "$lib" -framework NodeMobile -Xlinker -rpath -Xlinker @executable_path/Frameworks -o "$dest"
  xcrun otool -L "$dest" |grep 'NodeMobile'
done
cat >"$app/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>Probe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>LSRequiresIPhoneOS</key><true/>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict>
<key>UIApplicationSupportsMultipleScenes</key><false/>
<key>UISceneConfigurations</key><dict><key>UIWindowSceneSessionRoleApplication</key><array>
<dict><key>UISceneDelegateClassName</key><string>Probe.ProbeScene</string></dict>
</array></dict></dict></dict></plist>
EOF
cmp "$framework/ios-arm64-simulator/NodeMobile.framework/NodeMobile" "$app/Frameworks/NodeMobile.framework/NodeMobile"
codesign --force --sign - --timestamp=none "$app/Frameworks/NodeMobile.framework" >"$out/codesign.log" 2>&1
codesign --force --sign - --timestamp=none "$app" >>"$out/codesign.log" 2>&1
codesign --verify --strict "$app/Frameworks/NodeMobile.framework"
codesign --verify --deep --strict "$app"
echo "Embedded framework and simulator host pass ad hoc verification"
# Keep the probe independent of the engine, product hosts and their data.
installed=false
cleanup() {
  if $installed; then xcrun simctl uninstall "$sim" "$bundle"; fi
}
trap cleanup EXIT
index=0
for sim in "$@"; do
  index=$((index+1))
  xcrun simctl install "$sim" "$app"
  installed=true
  container="$(xcrun simctl get_app_container "$sim" "$bundle" data)"
  xcrun simctl launch "$sim" "$bundle" >"$out/launch-$index.log"
  report="$container/Documents/result.json"
  for attempt in {1..45}; do if [[ -s "$report" ]]; then break; fi; sleep 1; done
  test -s "$report"
  cp "$report" "$out/result-$index.json"
  cat "$report"
  cleanup
  installed=false
  test "$(plutil -extract passed raw -o - "$out/result-$index.json")" = true
done
