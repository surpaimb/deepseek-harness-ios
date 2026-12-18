#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# != 5 ]]; then
  printf 'Usage: %s <booted-simulator-UDID> <verified-simulator-app> <DSHRuntime-simulator-products> <directory-containing-Python.framework-headers> <staged-Engine-main.mjs>\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
resources="$(cd "$2" && pwd)"
products="$(cd "$3" && pwd)"
python_headers="$(cd "$4" && pwd)"
engine="$5"
if ! xcrun simctl list devices booted -j | python3 -c 'import json,sys
assert any(row["udid"] == sys.argv[1] for records in json.load(sys.stdin)["devices"].values() for row in records)' "$device"; then
  printf 'Choose an already booted simulator.\n' >&2
  exit 2
fi
test -f "$engine"
test -f "$python_headers/Python.framework/Headers/Python.h"
test -f "$products/DSHRuntime.o"
test -f "$products/DSHWorkspacePOSIX.o"
test -d "$resources/PythonResources/OfflinePip"
test -d "$resources/WorkspacePython"
mkdir -p "$root/.artifacts"
out="$(mktemp -d "$root/.artifacts/workspace-python-packages-ios.XXXXXX")"
echo "Workspace Python package artifacts: $out"
bundle="dev.dshruntime.workspace-python-packages-smoke.$(uuidgen | tr '[:upper:]' '[:lower:]')"
name=DSHWorkspacePythonPackagesSmoke
app="$out/$name.app"
mkdir -p "$app/Frameworks" "$out/workspace"

sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
target=arm64-apple-ios17.0-simulator
python_host="$root/Examples/CPythonSmoke"
xcrun --sdk iphonesimulator clang -target "$target" -isysroot "$sdk" -fobjc-arc -F "$python_headers" \
  -c "$python_host/DSHBundledPython.m" -o "$out/DSHBundledPython.o"
cat >"$out/DSHWorkspacePOSIX.modulemap" <<EOF
module DSHWorkspacePOSIX {
    umbrella header "$root/Sources/DSHWorkspacePOSIX/include/DSHWorkspacePOSIX.h"
    export *
}
EOF
if ! xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 6 -target "$target" -sdk "$sdk" -I "$products" \
    -Xcc "-fmodule-map-file=$out/DSHWorkspacePOSIX.modulemap" -import-objc-header "$python_host/DSHBundledPython.h" \
    "$python_host/DSHPythonHostTool.swift" "$root/Optional/CPython/"{DSHWorkspacePython.swift,DSHWorkspacePythonSheet.swift} \
    "$root/Examples/WorkspacePythonSmoke/WorkspacePythonPackagesSmoke.swift" \
    "$out/DSHBundledPython.o" "$products/DSHRuntime.o" "$products/DSHWorkspacePOSIX.o" \
    -F "$resources/Frameworks" -framework Python -Xlinker -rpath -Xlinker @executable_path/Frameworks \
    -o "$app/$name" >"$out/compile.log" 2>&1; then
  cat "$out/compile.log" >&2
  exit 1
fi

cp -cR "$resources/"{PythonResources,WorkspacePython,dsh-ios-runtime_DSHRuntime.bundle} "$app/"
cp -cR "$resources/Frameworks/Python.framework" "$resources/Frameworks/"DSHPython_*.framework "$app/Frameworks/"
if [[ -n "${DSH_WORKSPACE_PYTHON_OFFLINE_PIP_STAGE:-}" ]]; then
  staged_pip="$DSH_WORKSPACE_PYTHON_OFFLINE_PIP_STAGE"
  cp "$staged_pip/Lock.json" "$app/PythonResources/OfflinePip/"
  cp -cR "$staged_pip/wheels/." "$app/PythonResources/OfflinePip/wheels/"
  cp -cR "$staged_pip/Licenses/." "$app/PythonResources/OfflinePip/Licenses/"
fi
cp "$python_host/dsh_pip_offline.py" "$app/PythonResources/app/"
python3 "$root/Examples/WorkspacePythonSmoke/make-local-wheel-fixtures.py" "$app/LocalWheelFixtures"
cp "$root/Optional/CPython/Resources/"{workspace-python.html,workspace-python-worker.mjs} "$app/WorkspacePython/"
cat >"$app/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleDisplayName</key><string>Workspace Python packages</string>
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
xcrun vtool -show-build "$app/$name" >"$out/app-platform.txt"

engine_pid=''
model_pid=''
installed=false
cleanup() {
  local status=$?
  for pid in "$model_pid" "$engine_pid"; do
    if [[ -n "$pid" ]]; then kill "$pid" >/dev/null 2>&1 || true; wait "$pid" >/dev/null 2>&1 || true; fi
  done
  if $installed; then
    xcrun simctl terminate "$device" "$bundle" >"$out/cleanup.log" 2>&1 || true
    if xcrun simctl uninstall "$device" "$bundle" >>"$out/cleanup.log" 2>&1 &&
       ! xcrun simctl get_app_container "$device" "$bundle" >/dev/null 2>&1; then
      echo "Removed $bundle" >>"$out/cleanup.log"
    else
      printf 'Unable to verify fixture removal.\n' >&2
      status=1
    fi
  fi
  exit "$status"
}
trap cleanup EXIT
xcrun simctl install "$device" "$app"
installed=true
token="$(openssl rand -hex 32)"
node "$engine" "$out/engine-ready.json" "$token" "$out/engine-data" >"$out/engine.log" 2>&1 &
engine_pid=$!
node "$root/Examples/WorkspacePythonSmoke/package-model-fixture.mjs" "$out/model-port" >"$out/model.log" 2>&1 &
model_pid=$!
for attempt in {1..20}; do
  [[ -s "$out/engine-ready.json" && -s "$out/model-port" ]] && break
  kill -0 "$engine_pid" "$model_pid"
  sleep 1
done
engine_port="$(plutil -extract port raw -o - "$out/engine-ready.json")"
SIMCTL_CHILD_DSH_PYTHON_PACKAGE_ENGINE_PORT="$engine_port" SIMCTL_CHILD_DSH_PYTHON_PACKAGE_ENGINE_TOKEN="$token" \
SIMCTL_CHILD_DSH_PYTHON_PACKAGE_MODEL_PORT="$(cat "$out/model-port")" SIMCTL_CHILD_DSH_PYTHON_PACKAGE_ENGINE_WORKSPACE="$out/workspace" \
  xcrun simctl launch "$device" "$bundle"
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
report="$container/Documents/workspace-python-package-report.json"
for attempt in {1..80}; do
  [[ -f "$report" ]] && break
  sleep 1
done
if [[ ! -f "$report" ]]; then
  cat "$out/model.log" "$out/engine.log" >&2
  exit 1
fi
cp "$report" "$out/report.json"
plutil -p "$out/report.json"
[[ "$(plutil -extract passed raw -o - "$out/report.json")" == true ]]
