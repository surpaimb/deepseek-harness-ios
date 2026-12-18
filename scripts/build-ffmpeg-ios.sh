#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf 'Usage: [DSH_FFMPEG_VERSION=9.1|9.0.2] %s [build-directory]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
version="${DSH_FFMPEG_VERSION:-9.1}"
case "$version" in
  9.1)
    sha=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
    default_work="$root/.artifacts/ffmpeg-ios"
    ;;
  9.0.2)
    sha=8c3850283eb25fa026482078a04051e0be17347b09ef81a0849bec15a96e002e
    default_work="$root/.artifacts/ffmpeg-ios-9.0.2"
    ;;
  *) printf 'Unsupported FFmpeg version: %s\n' "$version" >&2; exit 2 ;;
esac
work="${1:-$default_work}"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
lock="$work/.build-lock"
if ! mkdir "$lock"; then
  printf 'Another FFmpeg build is using %s\n' "$work" >&2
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
version_stamp="$work/.source-version"
if [[ -f "$version_stamp" ]]; then
  if [[ "$(cat "$version_stamp")" != "$version" ]]; then
    printf 'Choose a separate build directory for FFmpeg %s.\n' "$version" >&2
    exit 1
  fi
elif [[ "$version" != 9.1 && ( -e "$work/iphonesimulator" || -e "$work/iphoneos" || -e "$work/DSHFFmpeg.xcframework" ) ]]; then
  printf 'Choose a clean build directory for FFmpeg %s.\n' "$version" >&2
  exit 1
fi
source_url="https://ffmpeg.org/releases/ffmpeg-$version.tar.xz"
archive="$work/ffmpeg-$version.tar.xz"
if [[ ! -f "$archive" ]]; then
  if [[ "${DSH_FFMPEG_OFFLINE:-0}" == 1 ]]; then
    printf 'Missing local FFmpeg source archive: %s\n' "$archive" >&2
    exit 1
  fi
  partial="$(mktemp "$work/ffmpeg-source.XXXXXX")"
  curl --disable --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
    --retry 2 --max-time 90 "$source_url" -o "$partial"
  printf '%s  %s\n' "$sha" "$partial" | shasum -a 256 -c
  mv "$partial" "$archive"
  partial=
fi
printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c
printf '%s\n' "$version" > "$version_stamp"
source_dir="$work/ffmpeg-$version"
tar -xf "$archive" -C "$work"

build_slice() {
  local platform="$1" target="$2" build="$work/$1/build" framework="$work/$1/DSHFFmpeg.framework"
  local sysroot clang source object
  sysroot="$(xcrun --sdk "$platform" --show-sdk-path)"
  clang="$(xcrun --sdk "$platform" --find clang)"
  mkdir -p "$build" "$framework/Headers" "$framework/Modules" "$framework/Licenses"
  (
    cd "$build"
    "$source_dir/configure" --target-os=darwin --arch=aarch64 --enable-cross-compile \
      --cc="$clang" --sysroot="$sysroot" --extra-cflags="-target $target" \
      --extra-ldflags="-target $target" --disable-everything --disable-programs --disable-doc \
      --disable-avdevice --disable-network --disable-autodetect --disable-debug \
      --disable-gpl --disable-version3 --disable-nonfree --enable-pic --enable-zlib --enable-videotoolbox \
      --enable-demuxer=mov,wav,mp3,flac --enable-parser=aac,h264,hevc,mpegaudio,flac \
      --enable-decoder=aac,h264,hevc,mpeg4,mp3,flac,pcm_s16le,pcm_s24le,pcm_s32le,pcm_f32le \
      --enable-filter=buffer,buffersink,crop,fps,hflip,pad,scale,transpose,vflip \
      --enable-muxer=mp4 --enable-encoder=png,mpeg4,h264_videotoolbox,hevc_videotoolbox,aac \
      >configure.log 2>&1 || { tail -n 60 configure.log >&2; exit 1; }
    if grep -Eq '^#define CONFIG_(NETWORK|[A-Z0-9_]+_PROTOCOL) 1$' config.h config_components.h; then
      printf 'The FFmpeg configuration enabled network or URL protocol support\n' >&2
      exit 1
    fi
    make -j "${DSH_FFMPEG_JOBS:-4}" >make.log 2>&1 || { tail -n 60 make.log >&2; exit 1; }
  )
  local projection_dir="$build/dsh-ffprobe"
  mkdir -p "$projection_dir"
  local probe_objects=()
  for source in "$root/Optional/FFmpeg/DSHFFprobeProjection.c" "$source_dir/fftools/textformat/"*.c; do
    object="$projection_dir/$(basename "${source%.c}").o"
    "$clang" -target "$target" -isysroot "$sysroot" -O2 -fvisibility=hidden -ffunction-sections -fdata-sections \
      -Wno-switch -Wno-parentheses -Wno-pointer-sign -Wno-dangling-else \
      -I"$source_dir" -I"$build" -c "$source" -o "$object"
    probe_objects+=("$object")
  done
  "$clang" -target "$target" -isysroot "$sysroot" -dynamiclib -fobjc-arc -Wall -Wextra -Werror \
    -I"$source_dir" -I"$build" -I"$root/Optional/FFmpeg/Include" \
    "$root/Optional/FFmpeg/DSHFFmpeg.m" "${probe_objects[@]}" \
    "$build/libavfilter/libavfilter.a" "$build/libavformat/libavformat.a" "$build/libavcodec/libavcodec.a" \
    "$build/libswscale/libswscale.a" "$build/libswresample/libswresample.a" "$build/libavutil/libavutil.a" \
    -lz -framework Foundation -framework CoreMedia -framework CoreVideo -framework VideoToolbox \
    -Wl,-dead_strip -Wl,-exported_symbols_list,"$root/Optional/FFmpeg/Exports.txt" \
    -install_name @rpath/DSHFFmpeg.framework/DSHFFmpeg \
    -compatibility_version 1.0 -current_version 1.0 -o "$framework/DSHFFmpeg"
  if nm "$framework/DSHFFmpeg" | grep -E '(_dsh_unused_ffprobe_main|_avtextwriter_create_stdout|_avtextwriter_create_file)$' >/dev/null; then
    printf 'The unavailable ffprobe process or filesystem writer survived linking\n' >&2
    exit 1
  fi
  cp "$root/Optional/FFmpeg/Include/DSHFFmpeg.h" "$framework/Headers/"
  cp "$root/Optional/FFmpeg/Include/module.modulemap" "$framework/Modules/"
  cp "$source_dir/COPYING.LGPLv2.1" "$source_dir/LICENSE.md" "$framework/Licenses/"
  printf 'FFmpeg %s\n%s\nSHA-256 %s\n' "$version" "$source_url" "$sha" > "$framework/Licenses/SourceVersion.txt"
  cp "$root/Optional/FFmpeg/Info.plist" "$framework/Info.plist"
  plutil -replace CFBundleShortVersionString -string "$version" "$framework/Info.plist"
  xcrun vtool -show-build "$framework/DSHFFmpeg" >"$work/$platform/framework-platform.txt"
}

build_slice iphonesimulator arm64-apple-ios15.0-simulator
build_slice iphoneos arm64-apple-ios15.0
assembled="$(mktemp -d "$work/xcframework.XXXXXX")"
xcodebuild -create-xcframework \
  -framework "$work/iphonesimulator/DSHFFmpeg.framework" \
  -framework "$work/iphoneos/DSHFFmpeg.framework" -output "$assembled/DSHFFmpeg.xcframework"
if [[ -d "$work/DSHFFmpeg.xcframework" ]]; then
  mv "$work/DSHFFmpeg.xcframework" "$assembled/previous.xcframework"
fi
if ! mv "$assembled/DSHFFmpeg.xcframework" "$work/DSHFFmpeg.xcframework"; then
  if [[ -d "$assembled/previous.xcframework" ]]; then
    mv "$assembled/previous.xcframework" "$work/DSHFFmpeg.xcframework"
  fi
  exit 1
fi
printf 'FFmpeg XCFramework: %s\n' "$work/DSHFFmpeg.xcframework"
