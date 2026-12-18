#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
  printf 'Usage: %s staging-directory [bundled-module.py ...]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
artifacts="$1"
shift
version="${DSH_CPYTHON_VERSION:-3.14.10}"
case "$version" in
  3.14.10) cache="$root/.artifacts/cpython-ios-b14" ;;
  3.15.2) cache="$root/.artifacts/cpython-ios-3152" ;;
  *) printf 'Unsupported embedded CPython release: %s\n' "$version" >&2; exit 2 ;;
esac
mkdir -p "$artifacts" "$cache"

if [[ -e "$artifacts/Python.xcframework" || -e "$artifacts/PythonResources" ]]; then
  printf 'CPython staging destination already exists: %s\n' "$artifacts" >&2
  exit 1
fi
for module in "$@"; do
  if [[ ! -f "$module" || "$module" != *.py || "${module##*/}" == dsh_python_runner.py ]]; then
    printf 'Expected a trusted bundled Python module: %s\n' "$module" >&2
    exit 2
  fi
done

fetch_pinned() {
  local url="$1" digest="$2" saved="$3" partial
  shift 3
  if [[ ! -f "$saved" ]]; then
    if [[ "${DSH_CPYTHON_OFFLINE:-0}" == 1 ]]; then
      printf 'Missing offline CPython artifact: %s\n' "$saved" >&2
      return 1
    fi
    partial="$(mktemp "$cache/.download.XXXXXX")"
    if ! curl --disable --proto '=https' --proto-redir '=https' --fail --silent --show-error \
        --location --retry 2 --max-time 90 "$@" "$url" -o "$partial" ||
       ! printf '%s  %s\n' "$digest" "$partial" | shasum -a 256 -c; then
      rm -f "$partial"
      return 1
    fi
    mv "$partial" "$saved"
  fi
  printf '%s  %s\n' "$digest" "$saved" | shasum -a 256 -c
}

if [[ "$version" == 3.15.2 ]]; then
  archive="$cache/python-3.15.2-iOS-XCframework.tar.gz"
  source='https://www.python.org/ftp/python/3.15.2'
  if [[ "${DSH_CPYTHON_USE_MIRROR:-0}" == 1 ]]; then source='https://repo.huaweicloud.com/python/3.15.2'; fi
  archive_digest='0f9fc7f61ceb8278a69fc7ec6089aad81789a96fa42f31cfe6d2f5f860d20a62'
  fetch_pinned "$source/${archive##*/}" "$archive_digest" "$archive" --max-time 420
else
  archive="$cache/Python-3.14-iOS-support.b14.tar.gz"
  fetch_pinned 'https://github.com/beeware/Python-Apple-support/releases/download/3.14-b14/Python-3.14-iOS-support.b14.tar.gz' \
    '703ff822529f46edcbcd8b88096b2544f6990f3109ad38b4b4b61bb489a7c1ee' "$archive"
  notice="$cache/BeeWare-LICENSE.txt"
  fetch_pinned 'https://api.github.com/repos/beeware/Python-Apple-support/contents/LICENSE?ref=75a4c3dcb4a338aba8528cd8145b01da0857db9e' \
    '3cfe3712fcd6d53d5055b49d1f2f7e6ad64434b90208bc98c1cbbda126b6dbc6' "$notice" \
    -H 'Accept: application/vnd.github.raw+json'
fi

if [[ "$version" == 3.15.2 ]]; then
  tar xf "$archive" -C "$artifacts" ./Python.xcframework
else
  tar xf "$archive" -C "$artifacts"
fi
framework="$artifacts/Python.xcframework"
resources="$artifacts/PythonResources"
standard_library="$framework/lib/python${version%.*}"
for platform in ios-arm64 ios-arm64_x86_64-simulator; do
  header="$framework/$platform/Python.framework/Headers/patchlevel.h"
  if [[ "$(awk '$2 == "PY_VERSION" { gsub(/"/, "", $3); print $3 }' "$header")" != "$version" ]]; then
    printf 'The %s CPython headers do not match the requested %s release.\n' "$platform" "$version" >&2
    exit 1
  fi
done
mkdir -p "$resources/stdlib" "$resources/app" "$resources/Licenses"
rsync -a --exclude='*.so' --exclude='*.pyc' --exclude='__pycache__' --exclude='test/' \
  --exclude='ensurepip/' --exclude='idlelib/' --exclude='tkinter/' --exclude='turtledemo/' \
  "$standard_library/" "$resources/stdlib/"
cp "$standard_library/LICENSE.txt" "$resources/Licenses/CPython.txt"
if [[ "$version" == 3.15.2 ]]; then
  printf '%s\n' 'CPython 3.15.2 iOS XCFramework, Python Software Foundation' \
    'https://www.python.org/downloads/release/python-3152/' \
    'https://www.python.org/ftp/python/3.15.2/python-3.15.2-iOS-XCframework.tar.gz' \
    "SHA-256: $archive_digest" > "$resources/Licenses/CPython-iOS-Source.txt"
else
  cp "$notice" "$resources/Licenses/BeeWare-Python-Apple-support.txt"
fi
cp "$root/Examples/CPythonSmoke/dsh_python_runner.py" "$resources/app/"
for module in "$@"; do cp "$module" "$resources/app/"; done
wheel_fetch=()
if [[ "${DSH_PYTHON_PACKAGES_OFFLINE:-0}" != 1 ]]; then wheel_fetch=(--fetch); fi
host_python="${DSH_PYTHON_BUILD_EXECUTABLE:-python3}"
locks="$root/Examples/CPythonSmoke"
if [[ "$version" == 3.15.2 ]]; then
  locks="$artifacts/PackageLocks"
  mkdir -p "$locks"
  "$host_python" - "$root/Examples/CPythonSmoke" "$locks" <<'PY'
import json
from pathlib import Path
import sys

source, output = map(Path, sys.argv[1:])
for name in ('python-packages.lock.json', 'python-offline-packages.lock.json'):
    lock = json.loads((source / name).read_text())
    lock['pythonVersion'] = '3.15.2'
    if 'pip' in lock:
        lock['pip']['source'] = 'Python.org CPython 3.15.2 iOS XCFramework ensurepip'
    (output / name).write_text(json.dumps(lock, indent=2) + '\n')
PY
fi
"$host_python" "$root/scripts/stage-ios-python-packages.py" \
  "$locks/python-packages.lock.json" "$cache/wheels" "$resources/packages" \
  ${wheel_fetch[@]+"${wheel_fetch[@]}"}
if [[ "${DSH_INCLUDE_OFFLINE_PIP:-0}" == 1 ]]; then
  "$host_python" -B "$root/scripts/stage-ios-offline-pip.py" \
    "$locks/python-offline-packages.lock.json" \
    "$standard_library/ensurepip/_bundled" "$cache/offline-wheels" "$resources/OfflinePip" \
    --fallback-wheelhouse "$cache/wheels" \
    ${wheel_fetch[@]+"${wheel_fetch[@]}"}
  cp "$root/Examples/CPythonSmoke/dsh_pip_offline.py" "$resources/app/"
  cp "$root/Examples/CPythonSmoke/OfflinePipNotices/"*.txt "$resources/OfflinePip/Licenses/"
  "$root/scripts/embed-cpython-offline-pip-ios.sh" --file-lists "$artifacts"
fi
