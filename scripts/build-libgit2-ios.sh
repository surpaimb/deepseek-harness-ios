#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf 'Usage: %s [build-directory]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="${1:-$root/.artifacts/libgit2-ios}"
mkdir -p "$work"
work="$(cd "$work" && pwd)"
if ! mkdir "$work/.build-lock"; then
  printf 'Another libgit2 build is using %s\n' "$work" >&2
  exit 1
fi
assembled=
cleanup() {
  [[ -z "$assembled" ]] || rm -rf "$assembled"
  [[ -z "${checkout:-}" ]] || rm -rf "$checkout"
  rmdir "$work/.build-lock"
}
trap cleanup EXIT

version=1.9.7
revision=49e408b3208bc3093757a1c2db938d3590f3f412
source_checkout="$work/upstream-sparse"
if [[ ! -d "$source_checkout/.git" ]]; then
  checkout="$(mktemp -d "$work/libgit2-source.XXXXXX")"
  git -c core.hooksPath=/dev/null clone --quiet --depth 1 --filter=blob:none --sparse --branch "v$version" \
    https://github.com/libgit2/libgit2.git "$checkout"
  test "$(git -C "$checkout" rev-parse HEAD)" = "$revision"
  git -C "$checkout" sparse-checkout set cmake deps include src
  mv "$checkout" "$source_checkout"
  checkout=
fi
if [[ "$(git -C "$source_checkout" rev-parse HEAD)" != "$revision" ||
      -n "$(git -C "$source_checkout" status --porcelain --untracked-files=all)" ]]; then
  printf 'Expected an unmodified libgit2 %s checkout at %s\n' "$version" "$source_checkout" >&2
  exit 1
fi
source_dir="$work/source-local"
mkdir -p "$work/Licenses" "$source_dir"
rm -f "$work/Licenses/libgit2-local-transports.patch"
rsync -a --delete --exclude=/.git "$source_checkout/" "$source_dir/"
patch --batch -p1 -d "$source_dir" < "$root/Optional/LibGit2/approved-https-transports.patch"
cp "$source_dir/COPYING" "$work/Licenses/libgit2-COPYING.txt"
cp "$root/Optional/LibGit2/approved-https-transports.patch" "$work/Licenses/libgit2-approved-https-transports.patch"
cp "$source_dir/deps/llhttp/LICENSE-MIT" "$work/Licenses/libgit2-llhttp-LICENSE-MIT.txt"

# NodeMobile exports its own llhttp. Give this pinned Git parser distinct symbols
# so the iOS linker cannot bind Git's parser calls to Node's incompatible copy.
/usr/bin/perl -pi -e 's/\bllhttp_(?=[a-zA-Z_])/dsh_git_llhttp_/g' \
  "$source_dir/deps/llhttp/"{api.c,http.c,llhttp.c,llhttp.h} \
  "$source_dir/src/libgit2/transports/"{httpparser.c,httpparser.h}

build_slice() {
  local platform="$1" build="$work/$1" sysroot clang target
  sysroot="$(xcrun --sdk "$platform" --show-sdk-path)"
  clang="$(xcrun --sdk "$platform" --find clang)"
  target=arm64-apple-ios15.0
  if [[ "$platform" == iphonesimulator ]]; then target+="-simulator"; fi
  mkdir -p "$build"
  cmake -S "$source_dir" -B "$build" -G 'Unix Makefiles' \
    -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT="$sysroot" -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DCMAKE_C_COMPILER="$clang" -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX="$build/install" -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTS=OFF \
    -DBUILD_CLI=OFF -DBUILD_EXAMPLES=OFF -DUSE_SSH=OFF -DUSE_HTTPS=SecureTransport -DUSE_NTLMCLIENT=OFF \
    -DUSE_GSSAPI=OFF -DUSE_ICONV=OFF -DUSE_SHA256=Builtin -DREGEX_BACKEND=builtin \
    >"$build/configure.log" 2>&1 || { tail -n 70 "$build/configure.log" >&2; exit 1; }
  cmake --build "$build" --target install --parallel "${DSH_LIBGIT2_JOBS:-4}" \
    >"$build/build.log" 2>&1 || { tail -n 70 "$build/build.log" >&2; exit 1; }
  "$clang" -std=c11 -O2 -Wall -Wextra -Werror -target "$target" -isysroot "$sysroot" \
    -I "$build/install/include" -c "$root/Optional/LibGit2/DSHRemoteGitBridge.c" -o "$build/DSHRemoteGitBridge.o"
  xcrun libtool -static -o "$build/libgit2-with-workspace.a" "$build/libgit2.a" "$build/DSHRemoteGitBridge.o"
  mv "$build/libgit2-with-workspace.a" "$build/install/lib/libgit2.a"
  cp "$root/Optional/LibGit2/"{module.modulemap,DSHLibGit2.h,DSHRemoteGitBridge.h} "$build/install/include/"
  cp "$source_dir/COPYING" "$build/install/include/libgit2-COPYING.txt"
  cp "$source_dir/deps/llhttp/LICENSE-MIT" "$build/install/include/libgit2-llhttp-LICENSE-MIT.txt"
  xcrun lipo -verify_arch arm64 "$build/install/lib/libgit2.a"
  xcrun nm -g "$build/install/lib/libgit2.a" | awk '
    $NF == "_dsh_git_llhttp_execute" && $(NF - 1) == "T" { namespaced = 1 }
    $NF == "_llhttp_execute" { unexpected = 1 }
    END { exit (!namespaced || unexpected) }
  '
  xcrun otool -l "$build/install/lib/libgit2.a" | awk '$1 == "platform" {print $2}' | sort -u >"$build/archive-platform.txt"
  test -s "$build/archive-platform.txt"
}

build_slice iphonesimulator
build_slice iphoneos
assembled="$(mktemp -d "$work/xcframework.XXXXXX")"
xcodebuild -create-xcframework \
  -library "$work/iphonesimulator/install/lib/libgit2.a" -headers "$work/iphonesimulator/install/include" \
  -library "$work/iphoneos/install/lib/libgit2.a" -headers "$work/iphoneos/install/include" \
  -output "$assembled/DSHLibGit2.xcframework"
if [[ -d "$work/DSHLibGit2.xcframework" ]]; then
  mv "$work/DSHLibGit2.xcframework" "$assembled/previous.xcframework"
fi
if ! mv "$assembled/DSHLibGit2.xcframework" "$work/DSHLibGit2.xcframework"; then
  if [[ -d "$assembled/previous.xcframework" ]]; then
    mv "$assembled/previous.xcframework" "$work/DSHLibGit2.xcframework"
  fi
  exit 1
fi
printf 'libgit2 XCFramework: %s\n' "$work/DSHLibGit2.xcframework"
