#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf 'Usage: %s [simulator-UDID|--device-build]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mode="${1:-}"
version="${DSH_CPYTHON_VERSION:-3.14.10}"
scheme=DSHCPythonSmoke
bundle_id=dev.dshruntime.cpython-smoke
run_id="$(uuidgen)"
artifacts="$root/.artifacts/cpython-ios-$run_id"
mkdir -p "$artifacts"
printf 'CPython iOS artifacts: %s\n' "$artifacts"

DSH_INCLUDE_OFFLINE_PIP=1 "$root/scripts/stage-cpython-ios.sh" "$artifacts" "$root/Examples/CPythonSmoke/dsh_cpython_fixture.py"

build_from_cached_simulator_products() {
  local base="$1" products="$2" host="$root/Examples/CPythonSmoke"
  local sdk target=arm64-apple-ios17.0-simulator
  sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
  test -f "$base/Engine/main.mjs"
  test -f "$products/DSHRuntime.o"
  test -f "$products/DSHWorkspacePOSIX.o"
  mkdir -p "$app/Frameworks"
  cp -cR "$base/Engine" "$base/dsh-ios-runtime_DSHRuntime.bundle" "$artifacts/PythonResources" "$app/"
  cp -cR "$base/Frameworks/NodeMobile.framework" \
    "$artifacts/Python.xcframework/ios-arm64_x86_64-simulator/Python.framework" "$app/Frameworks/"
  TARGET_BUILD_DIR="$artifacts" WRAPPER_NAME="$scheme.app" PLATFORM_NAME=iphonesimulator ARCHS=arm64 \
    PRODUCT_BUNDLE_IDENTIFIER="$bundle_id" CODE_SIGNING_ALLOWED=NO \
    "$root/scripts/embed-cpython-offline-pip-ios.sh" "$artifacts/Python.xcframework"
  xcrun --sdk iphonesimulator clang -target "$target" -isysroot "$sdk" -fobjc-arc -F "$app/Frameworks" \
    -c "$host/DSHBundledPython.m" -o "$artifacts/DSHBundledPython.o"
  cat > "$artifacts/DSHWorkspacePOSIX.modulemap" <<EOF
module DSHWorkspacePOSIX {
    umbrella header "$root/Sources/DSHWorkspacePOSIX/include/DSHWorkspacePOSIX.h"
    export *
}
EOF
  xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 6 -target "$target" -sdk "$sdk" -I "$products" \
    -Xcc "-fmodule-map-file=$artifacts/DSHWorkspacePOSIX.modulemap" -import-objc-header "$host/CPythonSmokeBridge.h" \
    "$host/CPythonSmokeApp.swift" "$host/DSHPythonHostTool.swift" "$artifacts/DSHBundledPython.o" \
    "$products/DSHRuntime.o" "$products/DSHWorkspacePOSIX.o" \
    -F "$app/Frameworks" -framework Python -framework NodeMobile -Xlinker -rpath -Xlinker @executable_path/Frameworks \
    -o "$app/$scheme"
  cat > "$app/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleExecutable</key><string>$scheme</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>17.0</string>
<key>LSRequiresIPhoneOS</key><true/>
<key>UILaunchScreen</key><dict/>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict></plist>
EOF
}

if [[ -n "${DSH_CPYTHON_SMOKE_REUSE_APP:-}${DSH_CPYTHON_SMOKE_REUSE_PRODUCTS:-}" ]]; then
  if [[ "$mode" == --device-build || -z "${DSH_CPYTHON_SMOKE_REUSE_APP:-}" || -z "${DSH_CPYTHON_SMOKE_REUSE_PRODUCTS:-}" ]]; then
    printf 'Simulator reuse requires both a verified simulator app and its Swift build products.\n' >&2
    exit 2
  fi
  app="$artifacts/$scheme.app"
  build_from_cached_simulator_products "$DSH_CPYTHON_SMOKE_REUSE_APP" "$DSH_CPYTHON_SMOKE_REUSE_PRODUCTS" \
    >"$artifacts/build.log" 2>&1
else
  cp "$root/Examples/CPythonSmoke/project.yml" "$root/Examples/CPythonSmoke/"*.swift "$root/Examples/CPythonSmoke/"*.m "$root/Examples/CPythonSmoke/"*.h "$artifacts/"
  "$root/scripts/stage-ios-engine.sh" "$artifacts/Engine"
  xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"
  flags=(-project "$artifacts/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$artifacts/build"
    -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES)
  if [[ "$mode" == --device-build ]]; then
    destination='generic/platform=iOS'
    suffix=iphoneos
    signing=(CODE_SIGNING_ALLOWED=NO)
  else
    destination='generic/platform=iOS Simulator'
    suffix=iphonesimulator
    signing=(CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES)
    if [[ "$version" == 3.15.2 ]]; then signing=(CODE_SIGNING_ALLOWED=NO); fi
  fi
  if ! xcodebuild "${flags[@]}" "${signing[@]}" -destination "$destination" build >"$artifacts/build.log" 2>&1; then
    tail -n 70 "$artifacts/build.log" >&2
    exit 1
  fi
  app="$artifacts/build/Build/Products/Debug-$suffix/$scheme.app"
fi

test -f "$app/Frameworks/Python.framework/Python"
test -f "$app/PythonResources/app/dsh_cpython_fixture.py"
test -f "$app/PythonResources/Licenses/CPython.txt"
test -f "$app/PythonResources/packages/DSHPythonPackages.lock.json"
test -f "$app/PythonResources/packages/wcwidth-0.2.14.dist-info/licenses/LICENSE"
test -f "$app/PythonResources/OfflinePip/Lock.json"
test -f "$app/PythonResources/OfflinePip/Licenses/LICENSE.md"
test -f "$app/PythonResources/OfflinePip/Licenses/Expat.txt"
test -f "$app/PythonResources/OfflinePip/Licenses/HACL-Star.txt"
test -f "$app/PythonResources/OfflinePip/lib/pip-26.2.2.dist-info/licenses/LICENSE.txt"
test -f "$app/Frameworks/DSHPython_zlib.framework/DSHPython_zlib"
test -f "$app/Frameworks/DSHPython_pyexpat.framework/DSHPython_pyexpat"
if [[ -n "$(find "$app" -name '*.so' -print -quit)" ]]; then
  printf 'Unexpected raw shared object in %s\n' "$app" >&2
  exit 1
fi
xcrun vtool -show-build "$app/$scheme" >"$artifacts/app-platform.txt"
printf 'Built app: %s\n' "$app"
if [[ -z "$mode" || "$mode" == --device-build ]]; then exit 0; fi

xcrun simctl bootstatus "$mode" -b
xcrun simctl install "$mode" "$app"
node "$root/Examples/CPythonSmoke/model-fixture.mjs" "$artifacts/model-port" >"$artifacts/model.log" 2>&1 &
model_pid=$!
cleanup_simulator() {
  kill "$model_pid" >/dev/null 2>&1 || true
  wait "$model_pid" 2>/dev/null || true
  xcrun simctl uninstall "$mode" "$bundle_id" >/dev/null 2>&1 || true
}
trap cleanup_simulator EXIT
for ((attempt=0; attempt<10; attempt++)); do
  [[ -s "$artifacts/model-port" ]] && break
  sleep 1
done
test -s "$artifacts/model-port"
SIMCTL_CHILD_DSH_PYTHON_SMOKE_RUN="$run_id" SIMCTL_CHILD_DSH_PYTHON_MODEL_PORT="$(cat "$artifacts/model-port")" \
  xcrun simctl launch "$mode" "$bundle_id"
container="$(xcrun simctl get_app_container "$mode" "$bundle_id" data)"
report="$container/Documents/python-$run_id.json"
for ((attempt=0; attempt<50; attempt++)); do
  [[ -f "$report" ]] && break
  sleep 1
done
test -f "$report"
cp "$report" "$artifacts/report.json"
plutil -p "$artifacts/report.json"
if plutil -extract error raw -o - "$report" >/dev/null 2>&1; then
  tail -n 20 "$artifacts/model.log" >&2
  exit 1
fi
[[ "$(plutil -extract implementation raw -o - "$report")" == cpython ]]
[[ "$(plutil -extract version raw -o - "$report")" == "$version" ]]
[[ "$(plutil -extract platform raw -o - "$report")" == ios ]]
for check in isolated userSiteDisabled bytecodeDisabled boundedStreams deadline cancellation recovered approvedTool bundledWheelLoaded devicePip devicePipIsolation approvedInstalledPackageTool; do
  if [[ "$(plutil -extract "$check" raw -o - "$report")" != true ]]; then
    printf 'CPython verification failed: %s\n' "$check" >&2
    exit 1
  fi
done
[[ "$(plutil -extract characterCounts.本 raw -o - "$report")" == 2 ]]
[[ "$(plutil -extract characterCounts.验 raw -o - "$report")" == 1 ]]
[[ "$(plutil -extract terminalWidth raw -o - "$report")" == 12 ]]
[[ "$(plutil -extract wheelVersion raw -o - "$report")" == 0.2.14 ]]
