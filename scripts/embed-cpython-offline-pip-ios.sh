#!/usr/bin/env bash
set -euo pipefail

resource_path="PythonResources/OfflinePip"
modules=(array binascii fcntl math mmap pyexpat select unicodedata zlib
  _bisect _blake2 _csv _heapq _json _md5 _pickle _queue _random _sha1 _sha2 _sha3 _socket _statistics _struct)

read_profile() {
  version="$(plutil -extract pythonVersion raw -o - "$1")"
  case "$version" in
    3.14.10) abi=314 ;;
    3.15.2) abi=315; modules+=(_math_integer) ;;
    *) printf 'Unsupported CPython extension profile: %s\n' "$version" >&2; exit 2 ;;
  esac
  library="python${version%.*}"
}

file_lists() {
  local inputs="$1/OfflinePipInputs.xcfilelist" outputs="$1/OfflinePipOutputs.xcfilelist"
  local source='$(DSH_PYTHON_OFFLINE_XCFRAMEWORK)' target='$(TARGET_BUILD_DIR)/$(WRAPPER_NAME)'
  local variant slice arch sdk platform_lib config_root name module
  read_profile "$1/$resource_path/Lock.json"
  printf '%s\n' "$source/build/iOS-dylib-Info-template.plist" > "$inputs"
  : > "$outputs"
  for variant in 'ios-arm64 arm64 iphoneos' 'ios-arm64_x86_64-simulator arm64 iphonesimulator' \
    'ios-arm64_x86_64-simulator x86_64 iphonesimulator'; do
    read -r slice arch sdk <<< "$variant"
    platform_lib="$source/$slice/lib-$arch/$library"
    config_root="$source/$slice/platform-config/$arch-$sdk"
    if [[ "$abi" == 315 ]]; then config_root="$platform_lib"; fi
    for name in "_sysconfigdata__ios_$arch-$sdk.py" "_sysconfig_vars__ios_$arch-$sdk.json"; do
      printf '%s\n' "$config_root/$name" >> "$inputs"
      printf '%s\n' "$target/$resource_path/native/$name" >> "$outputs"
    done
    for module in "${modules[@]}"; do
      name="$module.cpython-$abi-$sdk"
      printf '%s\n' "$platform_lib/lib-dynload/$name.so" >> "$inputs"
      printf '%s\n' "$target/$resource_path/native/$name.fwork" >> "$outputs"
    done
  done
  for module in "${modules[@]}"; do
    name="DSHPython_$module"
    printf '%s\n' "$target/Frameworks/$name.framework/"{Info.plist,"$name","$name.origin",_CodeSignature/CodeResources} >> "$outputs"
  done
  sort -u -o "$outputs" "$outputs"
}

if [[ $# == 2 && "$1" == --file-lists ]]; then file_lists "$2"; exit; fi
if [[ $# -ne 1 ]]; then
  printf 'Usage: %s Python.xcframework (during the Xcode app build)\n' "$0" >&2
  exit 2
fi
framework="$1"
app="$TARGET_BUILD_DIR/$WRAPPER_NAME"
resources="$app/$resource_path"
if [[ ! -f "$resources/Lock.json" ]]; then exit 0; fi
read_profile "$resources/Lock.json"

case "$PLATFORM_NAME:${ARCHS:-arm64}" in
  iphoneos:arm64) slice=ios-arm64; arch=arm64; sdk=iphoneos; plist_platform=iPhoneOS ;;
  iphonesimulator:arm64) slice=ios-arm64_x86_64-simulator; arch=arm64; sdk=iphonesimulator; plist_platform=iPhoneSimulator ;;
  iphonesimulator:x86_64) slice=ios-arm64_x86_64-simulator; arch=x86_64; sdk=iphonesimulator; plist_platform=iPhoneSimulator ;;
  *) printf 'Unsupported CPython pip target %s (%s).\n' "$PLATFORM_NAME" "$ARCHS" >&2; exit 1 ;;
esac

platform_lib="$framework/$slice/lib-$arch/$library"
config_root="$framework/$slice/platform-config/$arch-$sdk"
if [[ "$abi" == 315 ]]; then config_root="$platform_lib"; fi
mkdir -p "$resources/native"
cp "$config_root/_sysconfigdata__ios_$arch-$sdk.py" "$config_root/_sysconfig_vars__ios_$arch-$sdk.json" "$resources/native/"
work="$(mktemp -d "${TARGET_TEMP_DIR:-${TMPDIR:-/tmp}}/dsh-pip-frameworks.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# Only the reviewed CPython standard-library support modules from the pinned Xcode distribution.
for module in "${modules[@]}"; do
  source="$platform_lib/lib-dynload/$module.cpython-$abi-$sdk.so"
  executable="DSHPython_$module"
  bundle_path="Frameworks/$executable.framework"
  installed="$app/$bundle_path"
  bundle="$work/$bundle_path"
  marker="$resource_path/native/$module.cpython-$abi-$sdk.fwork"
  mkdir -p "$bundle"
  cp "$source" "$bundle/$executable"
  cp "$framework/build/iOS-dylib-Info-template.plist" "$bundle/Info.plist"
  plutil -replace CFBundleExecutable -string "$executable" "$bundle/Info.plist"
  plutil -replace CFBundleIdentifier -string "${PRODUCT_BUNDLE_IDENTIFIER}.python.${module//_/-}" "$bundle/Info.plist"
  plutil -replace CFBundlePackageType -string FMWK "$bundle/Info.plist"
  plutil -replace CFBundleSupportedPlatforms.0 -string "$plist_platform" "$bundle/Info.plist"
  printf '%s\n' "$bundle_path/$executable" > "$app/$marker"
  printf '%s\n' "$marker" > "$bundle/$executable.origin"
  if [[ "${CODE_SIGNING_ALLOWED:-NO}" == YES ]]; then
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" --timestamp=none "$bundle"
  fi
  mkdir -p "$installed"
  cp "$bundle/"{Info.plist,"$executable","$executable.origin"} "$installed/"
  if [[ "${CODE_SIGNING_ALLOWED:-NO}" == YES ]]; then
    mkdir -p "$installed/_CodeSignature"
    cp "$bundle/_CodeSignature/CodeResources" "$installed/_CodeSignature/"
  fi
done
