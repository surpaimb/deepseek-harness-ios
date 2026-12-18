#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 [--prepare | --build | --build-simulator]"
  echo "DSH_NODE_IOS_CACHE can point to a directory containing the three pinned archives."
  echo "DSH_NODE_IOS_WORK selects the directory for prepared sources and intermediates."
}

mode=${1:---prepare}
case "$mode" in
  --prepare|--build|--build-simulator) ;;
  --help|-h) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then usage >&2; exit 2; fi

if [[ "$mode" != --prepare ]]; then
  if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
    echo "The iOS framework build requires an Apple Silicon Mac with Xcode." >&2
    exit 1
  fi
  xcodebuild -version
  xcrun --sdk iphonesimulator --show-sdk-path
  if [[ "$mode" == --build ]]; then
    xcrun --sdk iphoneos --show-sdk-path
  fi
fi

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=${DSH_NODE_IOS_WORK:-"$root/.artifacts/node-ios"}
cache=${DSH_NODE_IOS_CACHE:-"$work/downloads"}
mkdir -p "$work" "$cache"
work=$(cd "$work" && pwd)
cache=$(cd "$cache" && pwd)
source_dir="$work/source"
framework="$root/Vendor/NodeMobile.xcframework"

node_version=24.23.0
previous_version=24.22.0
recipe_commit=5225fdc462fbe14abba6b6dcfbd3399086297c8b
node_sha256=762120ef4b869f99a4225f6b5c469a6f62e103569b4888ae0f56da82e14b404e
previous_sha256=41f97cff2c666f1f8293dc5f85c65e8dd605c16b43fd9febd49ede32ee1e0329
recipe_sha256=ecac542a3c9c261046815f7b62a5defc519e0090aafc3ccb682abfab1a0abf07

checksum() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

download() {
  local name=$1 url=$2 expected=$3 file="$cache/$1"
  if [[ ! -f "$file" || "$(checksum "$file")" != "$expected" ]]; then
    printf 'Downloading %s\n' "$name"
    curl --fail --location --silent --show-error --retry 2 --connect-timeout 20 \
      --output "$file.partial" "$url"
    if [[ "$(checksum "$file.partial")" != "$expected" ]]; then
      echo "SHA-256 mismatch for $file.partial" >&2
      return 1
    fi
    mv -f "$file.partial" "$file"
  fi
}

download "node-v$node_version.tar.xz" \
  "https://nodejs.org/dist/v$node_version/node-v$node_version.tar.xz" "$node_sha256"
download "node-v$previous_version.tar.xz" \
  "https://nodejs.org/dist/v$previous_version/node-v$previous_version.tar.xz" "$previous_sha256"
download "nodejs-mobile-$recipe_commit.tar.gz" \
  "https://codeload.github.com/digidem/nodejs-mobile/tar.gz/$recipe_commit" "$recipe_sha256"

if [[ -e "$source_dir" ]]; then
  echo "$source_dir already exists. Move it aside before preparing a new source tree." >&2
  exit 1
fi

scratch=$(mktemp -d "$work/prepare.XXXXXXXX")
previous="$scratch/previous"
recipe="$scratch/recipe"
mkdir -p "$previous" "$recipe" "$source_dir"
tar -xJf "$cache/node-v$node_version.tar.xz" -C "$source_dir" --strip-components=1
tar -xJf "$cache/node-v$previous_version.tar.xz" -C "$previous" --strip-components=1
tar -xzf "$cache/nodejs-mobile-$recipe_commit.tar.gz" -C "$recipe" --strip-components=1

git init --quiet "$source_dir"
git -C "$source_dir" config core.autocrlf false
git -C "$source_dir" config core.longpaths true
git -C "$source_dir" config user.name 'dsh-ios-runtime prepare'
git -C "$source_dir" config user.email 'dsh-ios-runtime@invalid'
git -C "$source_dir" config commit.gpgSign false
git -C "$source_dir" config merge.conflictStyle merge

# Add the preimage blobs for the patch paths from the previous release. Git
# uses them for three-way application when context changed on the new base.
sed -n 's|^diff --git a/\([^ ]*\) b/.*|\1|p' "$recipe"/patches/*.patch |
  sort -u > "$scratch/patch-paths"
printf 'Indexing the Node.js %s patch base\n' "$previous_version"
(
  cd "$previous"
  while IFS= read -r path; do
    if [[ -f "$path" ]]; then printf '%s\n' "$path"; fi
  done < "$scratch/patch-paths" |
    git --git-dir="$source_dir/.git" --work-tree="$previous" hash-object \
      -w --no-filters --stdin-paths >/dev/null
)

# The verified archive supplies the unmodified Node tree. The index tracks
# the patch and overlay paths so this doesn't add a second copy of all of V8.
printf 'Indexing the Node.js %s target\n' "$node_version"
(
  cd "$source_dir"
  while IFS= read -r path; do
    if [[ -f "$path" ]]; then printf '%s\0' "$path"; fi
  done < "$scratch/patch-paths" > "$scratch/target-paths"
  git --literal-pathspecs add --force --pathspec-from-file="$scratch/target-paths" --pathspec-file-nul
  git commit --quiet -m "Paths patched in the Node.js $node_version release archive"
)

merge_parallel_status() {
  local status_file=test/parallel/parallel.status
  local expected_objects actual_objects
  expected_objects='d13efc8ac172c7d698e62f846c7c431225a7b002
38581a1e403a44891bae7fd9d5d1c88cf5931ae4
0536fbccdd96b6af60aefce742177cf69af59f75'
  if [[ "$(git -C "$source_dir" diff --name-only --diff-filter=U)" != "$status_file" ]]; then
    return 1
  fi
  actual_objects=$(git -C "$source_dir" ls-files -u -- "$status_file" | awk '{print $2}')
  if [[ "$actual_objects" != "$expected_objects" ]]; then return 1; fi

  # Keep the mobile test sections from the patch and the new upstream RISC-V
  # section. Upstream 24.23.0 removed this old three-line ASan exception.
  awk '
    /^<<<<<<< HEAD$/ || /^=======$/ || /^>>>>>>> test: skip\/adapt parallel and sequential tests for mobile$/ { next }
    /^\[\$asan==on\]$/ { getline; getline; getline; next }
    { print }
  ' "$source_dir/$status_file" > "$scratch/parallel.status"
  cat "$scratch/parallel.status" > "$source_dir/$status_file"
  git -C "$source_dir" add -- "$status_file"
  git -C "$source_dir" am --continue --quiet
}

while IFS= read -r entry || [[ -n "$entry" ]]; do
  case "$entry" in
    ''|\#*) continue ;;
    # The release archive already excludes upstream GitHub workflows and
    # .gitignore. Keep its README and build the runtime from the other patches.
    doc-build-mobile-notes-and-ignores.patch|ci-remove-upstream-only-workflows-and-config.patch)
      continue ;;
  esac
  if git -C "$source_dir" am --quiet --3way --keep-cr --whitespace=nowarn "$recipe/patches/$entry"; then
    continue
  fi
  if [[ "$entry" == test-skip-adapt-parallel-and-sequential-tests-for-mo.patch ]] && merge_parallel_status; then
    continue
  fi
  echo "Mobile patch $entry stopped. Source and Git conflict state are in $source_dir." >&2
  exit 1
done < "$recipe/patches/series"

( cd "$recipe/mobile-src" && tar -cf - . ) | ( cd "$source_dir" && tar -xf - )
version_header="$source_dir/src/node_mobile_version.h"
awk '
  $2 == "NODE_MOBILE_MAJOR_VERSION" { $3 = 24 }
  $2 == "NODE_MOBILE_MINOR_VERSION" { $3 = 23 }
  $2 == "NODE_MOBILE_PATCH_VERSION" { $3 = 0 }
  { print }
' "$version_header" > "$scratch/node_mobile_version.h"
cat "$scratch/node_mobile_version.h" > "$version_header"
(
  cd "$recipe/mobile-src"
  find . \( -type f -o -type l \) -print0
) > "$scratch/overlay-paths"
git -C "$source_dir" --literal-pathspecs add --force \
  --pathspec-from-file="$scratch/overlay-paths" --pathspec-file-nul
git -C "$source_dir" commit --quiet -m "Digidem mobile overlay and $node_version mobile metadata"

version=$(awk '
  $2 == "NODE_MAJOR_VERSION" { major = $3 }
  $2 == "NODE_MINOR_VERSION" { minor = $3 }
  $2 == "NODE_PATCH_VERSION" { patch = $3 }
  END { print major "." minor "." patch }
' "$source_dir/src/node_version.h")
if [[ "$version" != "$node_version" ]]; then
  echo "Version check failed: $version (expected $node_version)" >&2
  exit 1
fi
printf 'Prepared Node.js %s mobile sources at %s\n' "$version" "$source_dir"
printf 'Git tree of patch and overlay paths: '
git -C "$source_dir" rev-parse 'HEAD^{tree}'

if [[ "$mode" == --prepare ]]; then exit 0; fi
if [[ -e "$framework" ]]; then
  echo "$framework already exists. Move it aside before installing a new framework." >&2
  exit 1
fi

python3.12 -m venv "$scratch/python"
"$scratch/python/bin/python" -m pip install setuptools==80.9.0
export PATH="$scratch/python/bin:$PATH"
export NODEJS_MOBILE_FLAVOR=full
# The stock release definition embeds an absolute build directory as a C string.
# Keep the iOS static provider build, with a stable system-only module location.
python3.12 - "$source_dir/deps/openssl/openssl.gyp" <<'PYTHON'
from pathlib import Path
import sys

gyp = Path(sys.argv[1])
source = gyp.read_text()
definition = 'MODULESDIR="<(modules_dir)"'
if source.count(definition) != 1:
    raise SystemExit("Review the pinned OpenSSL MODULESDIR definition before building")
gyp.write_text(source.replace(definition, 'MODULESDIR="/usr/lib/ossl-modules"'))
PYTHON
# Normalize __FILE__ strings in the Node, V8 and dependency objects.
export CFLAGS="${CFLAGS:-} -ffile-prefix-map=$source_dir=."
export CXXFLAGS="${CXXFLAGS:-} -ffile-prefix-map=$source_dir=."
framework_settings="$scratch/NodeMobile.xcconfig"
# Match the Swift package's minimum OS and let the embedding app sign the framework.
cat > "$framework_settings" <<'EOF'
IPHONEOS_DEPLOYMENT_TARGET = 15.0
CODE_SIGNING_ALLOWED = NO
GCC_GENERATE_DEBUGGING_SYMBOLS = NO
OTHER_LDFLAGS = $(inherited) -Wl,-S
EOF
simulator_framework="$source_dir/out_ios_arm64-simulator/iphonesimulator-arm64/Release-iphonesimulator/NodeMobile.framework"
device_framework="$source_dir/out_ios_arm64/iphoneos-arm64/Release-iphoneos/NodeMobile.framework"
simulator_binary="$simulator_framework/NodeMobile"
binaries=("$simulator_binary")
if [[ "$mode" == --build ]]; then
  binaries+=("$device_framework/NodeMobile")
fi
(
  cd "$source_dir"
  export XCODE_XCCONFIG_FILE="$framework_settings"
  if [[ "$mode" == --build ]]; then
    bash tools/ios_framework_prepare.sh arm64
  fi
  bash tools/ios_framework_prepare.sh arm64-simulator
  mkdir -p out_ios
  if [[ "$mode" == --build ]]; then
    cp -R out_ios_arm64/iphoneos-arm64 out_ios/
    cp -R out_ios_arm64-simulator/iphonesimulator-arm64 out_ios/
    bash tools/ios_framework_prepare.sh combine_frameworks
  else
    xcodebuild -create-xcframework -framework "$simulator_framework" -output out_ios/NodeMobile.xcframework
  fi
)

for binary in "${binaries[@]}"; do
  xcrun lipo -verify_arch arm64 "$binary"
  xcrun vtool -show-build "$binary"
done
mkdir -p "$root/Vendor"
cp -R "$source_dir/out_ios/NodeMobile.xcframework" "$framework"
cp "$source_dir/LICENSE" "$root/Vendor/NodeMobile-LICENSE.txt"
printf 'Installed Node.js %s iOS XCFramework at %s\n' "$version" "$framework"
