#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf 'Usage: %s [build-directory]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$root/.artifacts/aec3-ios}"
mkdir -p "$work/downloads" "$work/sources"
work="$(cd "$work" && pwd)"
lock="$work/.build-lock"
if ! mkdir "$lock"; then
  printf 'Another AEC3 build is using %s\n' "$work" >&2
  exit 1
fi
partial=
assembled=
cleanup() {
  [[ -z "$partial" ]] || rm -f "$partial"
  [[ -z "$assembled" ]] || rm -rf "$assembled"
  rmdir "$lock"
}
trap cleanup EXIT

fetch() {
  local name="$1" url="$2" hash="$3" archive="$work/downloads/$1"
  if [[ ! -f "$archive" ]]; then
    partial="$(mktemp "$work/downloads/$name.XXXXXX")"
    curl --disable --proto '=https' --proto-redir '=https' --fail --silent --show-error \
      --location --retry 2 --max-time 90 "$url" -o "$partial"
    printf '%s  %s\n' "$hash" "$partial" | shasum -a 256 -c
    mv "$partial" "$archive"
    partial=
  fi
  printf '%s  %s\n' "$hash" "$archive" | shasum -a 256 -c
  tar -xf "$archive" -C "$work/sources"
}

fetch webrtc-audio-processing-2.1.tar.xz \
  https://www.freedesktop.org/software/pulseaudio/webrtc-audio-processing/webrtc-audio-processing-2.1.tar.xz \
  ae9302824b2038d394f10213cab05312c564a038434269f11dbf68f511f9f9fe
fetch abseil-cpp-20240722.0.tar.gz https://codeload.github.com/abseil/abseil-cpp/tar.gz/refs/tags/20240722.0 \
  f50e5ac311a81382da7fa75b97310e4b9006474f9560ac46f54a9967f07d4ae3

apm="$work/sources/webrtc-audio-processing-2.1"
absl="$work/sources/abseil-cpp-20240722.0"

build_slice() {
  local sdk="$1" triple="$2" slice="$work/$1" jobs="${DSH_AEC3_JOBS:-4}"
  local pkg_config sysroot clang clangxx archive
  local framework="$slice/DSHAEC3.framework"
  local archives=() setup=()
  pkg_config="$(command -v pkg-config)"
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  clang="$(xcrun --sdk "$sdk" --find clang)"
  clangxx="$(xcrun --sdk "$sdk" --find clang++)"
  mkdir -p "$framework/Headers" "$framework/Modules" "$framework/Licenses"

  cmake -S "$absl" -B "$slice/absl-build" -G Ninja \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sysroot" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DCMAKE_CXX_COMPILER="$clangxx" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_STANDARD=17 -DCMAKE_INSTALL_PREFIX="$slice/absl-prefix" \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DABSL_BUILD_TESTING=OFF -DABSL_PROPAGATE_CXX_STD=ON \
    -DBUILD_SHARED_LIBS=OFF >"$work/$sdk-absl-config.log" 2>&1 || { tail -n 45 "$work/$sdk-absl-config.log" >&2; exit 1; }
  cmake --build "$slice/absl-build" --target install --parallel "$jobs" >"$work/$sdk-absl-build.log" 2>&1 \
    || { tail -n 45 "$work/$sdk-absl-build.log" >&2; exit 1; }

  cat > "$slice/cross.ini" <<CROSS
[binaries]
c = '$clang'
cpp = '$clangxx'
ar = '$(xcrun --find ar)'
strip = '$(xcrun --find strip)'
pkg-config = '$pkg_config'
[host_machine]
system = 'darwin'
cpu_family = 'aarch64'
cpu = 'arm64'
endian = 'little'
[properties]
needs_exe_wrapper = true
pkg_config_libdir = ['$slice/absl-prefix/lib/pkgconfig']
[built-in options]
c_args = ['-target', '$triple', '-isysroot', '$sysroot']
cpp_args = ['-target', '$triple', '-isysroot', '$sysroot']
c_link_args = ['-target', '$triple', '-isysroot', '$sysroot']
cpp_link_args = ['-target', '$triple', '-isysroot', '$sysroot']
CROSS
  if [[ -f "$slice/apm-build/meson-private/coredata.dat" ]]; then setup=(--reconfigure); fi
  PKG_CONFIG_PATH= meson setup ${setup[@]+"${setup[@]}"} --cross-file "$slice/cross.ini" --wrap-mode=nofallback \
    --default-library=static --buildtype=release "$slice/apm-build" "$apm" >"$work/$sdk-apm-config.log" 2>&1 \
    || { tail -n 45 "$work/$sdk-apm-config.log" >&2; exit 1; }
  meson compile -C "$slice/apm-build" -j "$jobs" webrtc-audio-processing-2 >"$work/$sdk-apm-build.log" 2>&1 \
    || { tail -n 45 "$work/$sdk-apm-build.log" >&2; exit 1; }
  while IFS= read -r archive; do archives+=("$archive"); done < <(find "$slice/apm-build/webrtc" -type f -name '*.a' | sort)

  "$clangxx" -target "$triple" -isysroot "$sysroot" -std=c++17 -O2 -Wall -Wextra -Werror -dynamiclib \
    -I "$root/Optional/AEC3/Include" -isystem "$apm/webrtc" -isystem "$slice/absl-prefix/include" \
    "$root/Optional/AEC3/DSHAEC3.cc" "${archives[@]}" "$slice/absl-prefix/lib/"*.a \
    -framework Foundation -framework CFNetwork -framework Security -framework SystemConfiguration -framework UIKit \
    -Wl,-dead_strip -Wl,-exported_symbols_list,"$root/Optional/AEC3/Exports.txt" \
    -install_name @rpath/DSHAEC3.framework/DSHAEC3 -compatibility_version 1.0 -current_version 1.0 \
    -o "$framework/DSHAEC3"
  cp "$root/Optional/AEC3/Include/DSHAEC3.h" "$framework/Headers/"
  cp "$root/Optional/AEC3/Include/module.modulemap" "$framework/Modules/"
  cp "$root/Optional/AEC3/Info.plist" "$framework/"
  cp "$apm/COPYING" "$framework/Licenses/WebRTC-AudioProcessing-COPYING.txt"
  cp "$apm/webrtc/LICENSE" "$framework/Licenses/WebRTC-LICENSE.txt"
  cp "$apm/webrtc/PATENTS" "$framework/Licenses/WebRTC-PATENTS.txt"
  cp "$absl/LICENSE" "$framework/Licenses/Abseil-LICENSE.txt"
  cp "$apm/webrtc/third_party/pffft/LICENSE" "$framework/Licenses/PFFFT-LICENSE.txt"
  cp "$apm/webrtc/modules/third_party/fft/LICENSE" "$framework/Licenses/FFT-LICENSE.txt"
  cp "$apm/webrtc/common_audio/third_party/spl_sqrt_floor/LICENSE" "$framework/Licenses/SPL-Sqrt-LICENSE.txt"
  cp "$apm/webrtc/common_audio/third_party/ooura/LICENSE" "$framework/Licenses/Ooura-LICENSE.txt"
  xcrun vtool -show-build "$framework/DSHAEC3" > "$slice/framework-platform.txt"
  xcrun nm -gUj "$framework/DSHAEC3" | LC_ALL=C sort > "$slice/exports.txt"
  diff -u "$root/Optional/AEC3/Exports.txt" "$slice/exports.txt"
}

build_slice iphonesimulator arm64-apple-ios15.0-simulator
build_slice iphoneos arm64-apple-ios15.0
assembled="$(mktemp -d "$work/xcframework.XXXXXX")"
xcodebuild -create-xcframework -framework "$work/iphonesimulator/DSHAEC3.framework" \
  -framework "$work/iphoneos/DSHAEC3.framework" -output "$assembled/DSHAEC3.xcframework"
if [[ -d "$work/DSHAEC3.xcframework" ]]; then
  mv "$work/DSHAEC3.xcframework" "$assembled/previous.xcframework"
fi
if ! mv "$assembled/DSHAEC3.xcframework" "$work/DSHAEC3.xcframework"; then
  if [[ -d "$assembled/previous.xcframework" ]]; then
    mv "$assembled/previous.xcframework" "$work/DSHAEC3.xcframework"
  fi
  exit 1
fi
printf 'AEC3 XCFramework: %s\n' "$work/DSHAEC3.xcframework"
