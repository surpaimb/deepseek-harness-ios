#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# != 5 || ( "$1" != diff && "$1" != semver ) ]]; then
  printf 'Usage: %s <diff|semver> <simulator-UDID> <QuickJSSmoke-simulator-products> <quickjs-2026-06-04.tar.xz> <npm-package.json>\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
release="$1"
shift
device="$1"
products="$(cd "$2" && pwd)"
quickjs_archive="$3"
package="$4"
cached="$products/DSHQuickJSSmoke.app"
engine_mode="${DSH_QUICKJS_NPM_ENGINE:-embedded}"
case "$engine_mode" in
  embedded)
    test -f "$cached/Engine/main.mjs"
    test -d "$cached/Frameworks/NodeMobile.framework"
    engine_flags=(-import-objc-header "$root/Examples/QuickJSSmoke/QuickJSSmokeBridge.h"
      -F "$cached/Frameworks" -framework NodeMobile -Xlinker -rpath -Xlinker @executable_path/Frameworks)
    ;;
  host)
    host_engine="${DSH_QUICKJS_NPM_ENGINE_SCRIPT:-$cached/Engine/main.mjs}"
    test -f "$host_engine"
    engine_flags=(-D DSH_NPM_HOST_ENGINE -import-objc-header "$root/Optional/QuickJS/DSHQuickJS.h")
    ;;
  *) printf 'Set DSH_QUICKJS_NPM_ENGINE to embedded or host.\n' >&2; exit 2 ;;
esac
minimum_free_kib="${DSH_SMOKE_MIN_FREE_KIB:-}"
if [[ -n "$minimum_free_kib" && ! "$minimum_free_kib" =~ ^(0|[1-9][0-9]{0,11})$ ]]; then
  printf 'Set DSH_SMOKE_MIN_FREE_KIB to an integer number of KiB.\n' >&2
  exit 2
fi
check_space() {
  if [[ -z "$minimum_free_kib" ]]; then return; fi
  local available_kib
  available_kib="$(df -Pk "$1" | awk 'NR == 2 { print $4 }')"
  printf 'Free KiB: %s\n' "$available_kib"
  if [[ ! "$available_kib" =~ ^[0-9]+$ || "$available_kib" -lt "$minimum_free_kib" ]]; then
    printf 'This run requested at least %s KiB of free disk space.\n' "$minimum_free_kib" >&2
    return 1
  fi
}
check_space "$root"
test -f "$products/DSHRuntime.o"
test -f "$products/DSHWorkspacePOSIX.o"
test -f "$package"
artifacts="$(mktemp -d "$root/.artifacts/quickjs-npm-$release-ios.XXXXXX")"
printf 'QuickJS npm iOS artifacts: %s\n' "$artifacts"
printf '%s  %s\n' b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a "$quickjs_archive" | shasum -a 256 -c
tar xf "$quickjs_archive" -C "$artifacts"
quickjs="$artifacts/quickjs-2026-06-04"
bundle="dev.dshruntime.quickjs-npm-$release-smoke.$(uuidgen | tr '[:upper:]' '[:lower:]')"
name=DSHQuickJSNPMSmoke
app="$artifacts/$name.app"
mkdir "$app"

sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
target=arm64-apple-ios17.0-simulator
for part in quickjs cutils dtoa libregexp libunicode; do
  xcrun --sdk iphonesimulator clang -target "$target" -isysroot "$sdk" -std=gnu11 -D_GNU_SOURCE \
    '-DCONFIG_VERSION="2026-06-04"' -I"$quickjs" -c "$quickjs/$part.c" -o "$artifacts/$part.o"
done
xcrun --sdk iphonesimulator clang -target "$target" -isysroot "$sdk" -fobjc-arc \
  -I"$quickjs" -c "$root/Optional/QuickJS/DSHQuickJS.m" -o "$artifacts/DSHQuickJS.o"
cat >"$artifacts/DSHWorkspacePOSIX.modulemap" <<EOF
module DSHWorkspacePOSIX {
    umbrella header "$root/Sources/DSHWorkspacePOSIX/include/DSHWorkspacePOSIX.h"
    export *
}
EOF
if ! xcrun --sdk iphonesimulator swiftc -parse-as-library -swift-version 6 -target "$target" -sdk "$sdk" -I "$products" \
    -Xcc "-fmodule-map-file=$artifacts/DSHWorkspacePOSIX.modulemap" -Xcc "-I$root/Optional/QuickJS" \
    "${engine_flags[@]}" \
    "$root/Optional/QuickJS/"{DSHQuickJSProgram.swift,DSHQuickJSPluginStore.swift,DSHQuickJSPluginCatalog.swift} \
    "$root/Sources/DSHRuntime/DSHCatalogHTTP.swift" "$root/tooling/quickjs-npm/IOSQuickJSNPMSmoke.swift" \
    "$artifacts"/*.o "$products/DSHRuntime.o" "$products/DSHWorkspacePOSIX.o" \
    -o "$app/$name" >"$artifacts/compile.log" 2>&1; then
  tail -n 30 "$artifacts/compile.log" >&2
  exit 1
fi

# Reuse the resource bundle and, in embedded mode, the already staged Engine and NodeMobile.
cp -cR "$cached/dsh-ios-runtime_DSHRuntime.bundle" "$app/"
mkdir "$app/QuickJSLicenses"
cp "$quickjs/LICENSE" "$app/QuickJSLicenses/QuickJS.txt"
if [[ "$engine_mode" == embedded ]]; then cp -cR "$cached/Engine" "$cached/Frameworks" "$app/"; fi
cp "$package" "$app/npm-plugin.json"
cat >"$app/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle</string>
<key>CFBundleExecutable</key><string>$name</string>
<key>CFBundleDisplayName</key><string>QuickJS npm $release</string>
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
xcrun vtool -show-build "$app/$name" >"$artifacts/app-platform.txt"

state="$(xcrun simctl list devices --json | node -e '
let json = "";
process.stdin.on("data", data => json += data);
process.stdin.on("end", () => {
  const device = Object.values(JSON.parse(json).devices).flat().find(item => item.udid === process.argv[1]);
  if (device?.isAvailable) console.log(device.state);
});' "$device")"
started=false
installed=false
model_pid=''
engine_pid=''
cleanup() {
  for pid in "$model_pid" "$engine_pid"; do
    if [[ -n "$pid" ]]; then kill "$pid" >/dev/null 2>&1 || true; wait "$pid" >/dev/null 2>&1 || true; fi
  done
  if $installed; then
    xcrun simctl terminate "$device" "$bundle" >>"$artifacts/cleanup.log" 2>&1 || true
    if xcrun simctl uninstall "$device" "$bundle" >>"$artifacts/cleanup.log" 2>&1 &&
       ! xcrun simctl get_app_container "$device" "$bundle" >>"$artifacts/cleanup.log" 2>&1; then
      printf 'Removed %s\n' "$bundle" >>"$artifacts/cleanup.log"
    else
      printf 'Simulator fixture cleanup could not verify removal of %s.\n' "$bundle" >&2
    fi
  fi
  if $started; then xcrun simctl shutdown "$device" >/dev/null 2>&1 || true; fi
}
trap cleanup EXIT
case "$state" in
  Shutdown)
    if [[ "${DSH_QUICKJS_NPM_ALLOW_BOOT:-0}" != 1 ]]; then
      printf 'Select an already booted iOS simulator.\n' >&2
      exit 1
    fi
    xcrun simctl boot "$device"
    started=true
    ;;
  Booted) ;;
  *) printf 'Select an available, idle iOS simulator.\n' >&2; exit 1 ;;
esac
xcrun simctl bootstatus "$device" -b >"$artifacts/boot.log" 2>&1
if xcrun simctl get_app_container "$device" "$bundle" >/dev/null 2>&1; then
  printf 'The isolated fixture is already installed.\n' >&2
  exit 1
fi
if [[ -n "$minimum_free_kib" ]]; then check_space "$app" >"$artifacts/install-space.log"; fi
xcrun simctl install "$device" "$app"
installed=true
node "$root/tooling/quickjs-npm/ios-model-fixture.mjs" "$artifacts/model-port" "$release" >"$artifacts/model.log" 2>&1 &
model_pid=$!
if [[ "$engine_mode" == host ]]; then
  token="$(openssl rand -hex 32)"
  mkdir "$artifacts/workspace"
  node "$host_engine" "$artifacts/engine-ready.json" "$token" "$artifacts/engine-data" >"$artifacts/engine.log" 2>&1 &
  engine_pid=$!
fi
for attempt in {1..20}; do
  if [[ -s "$artifacts/model-port" && ( "$engine_mode" != host || -s "$artifacts/engine-ready.json" ) ]]; then break; fi
  kill -0 "$model_pid"
  if [[ -n "$engine_pid" ]]; then kill -0 "$engine_pid"; fi
  sleep 1
done
test -s "$artifacts/model-port"
launch=("SIMCTL_CHILD_DSH_QUICKJS_NPM_MODEL_PORT=$(cat "$artifacts/model-port")" "SIMCTL_CHILD_DSH_QUICKJS_NPM_RELEASE=$release")
if [[ "$engine_mode" == host ]]; then
  launch+=("SIMCTL_CHILD_DSH_QUICKJS_NPM_ENGINE_PORT=$(plutil -extract port raw -o - "$artifacts/engine-ready.json")"
    "SIMCTL_CHILD_DSH_QUICKJS_NPM_ENGINE_TOKEN=$token" "SIMCTL_CHILD_DSH_QUICKJS_NPM_ENGINE_WORKSPACE=$artifacts/workspace")
fi
env "${launch[@]}" xcrun simctl launch "$device" "$bundle"
container="$(xcrun simctl get_app_container "$device" "$bundle" data)"
report="$container/Documents/npm-report.json"
for attempt in {1..50}; do
  [[ -f "$report" ]] && break
  sleep 1
done
if [[ ! -f "$report" ]]; then
  cat "$artifacts/model.log" >&2
  exit 1
fi
cp "$report" "$artifacts/report.json"
plutil -p "$artifacts/report.json"
[[ "$(plutil -extract passed raw -o - "$artifacts/report.json")" == true ]]
