#!/usr/bin/env bash
# Stage a private build root. Only the final line on stdout is the directory.
set -euo pipefail
umask 077

if [[ $# != 1 || ! -d "$1" ]]; then
  echo "Usage: $0 <directory with setuptools wheel and optional source archives>" >&2
  exit 2
fi
wheel=setuptools-80.9.0-py3-none-any.whl
expected=062d34222ad13e0cc312a4c02d73f059e86a4acbfbdea8f8f76b28c99f306922
if [[ ! -f "$1/$wheel" || "$(shasum -a 256 < "$1/$wheel" | awk '{print $1}')" != "$expected" ]]; then
  echo "Missing or mismatched $wheel" >&2
  exit 1
fi
# Use a relocatable, standalone arm64 CPython. Never copy the caller's home,
# user site, installed third-party packages or virtual environments.
base=$(python3.12 -I -S -c 'import platform,sys; assert platform.machine()=="arm64"; print(sys.base_prefix)')
if [[ ! -f "$base/lib/libpython3.12.dylib" || ! -d "$base/lib/python3.12" ]]; then
  echo "Use a relocatable standalone CPython 3.12 installation." >&2
  exit 1
fi

work=$(mktemp -d /private/tmp/dsh-build.XXXXXXXX)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work"/{home,tmp,bin,cache,wheels,root/scripts,python/bin,python/lib}
cp "$(dirname "$0")/build-node-ios.sh" "$work/root/scripts/"
cp "$1/$wheel" "$work/wheels/"
for archive in "$1"/node-v*.tar.xz "$1"/nodejs-mobile-*.tar.gz; do
  if [[ -f "$archive" ]]; then cp "$archive" "$work/cache/"; fi
done
cp -L "$base/bin/python3.12" "$work/python/bin/"
cp -L "$base/lib/libpython3.12.dylib" "$work/python/lib/"
tar -C "$base/lib" --exclude site-packages --exclude __pycache__ -cf - python3.12 |
  tar -C "$work/python/lib" -xf -
ln -s python3.12 "$work/python/bin/python3"

# Limit parallelism in the upstream make invocations on large machines.
cat > "$work/bin/getconf" <<'LIMIT'
#!/bin/bash
if [[ "${1:-}" == _NPROCESSORS_ONLN ]] && (( $(/usr/bin/getconf _NPROCESSORS_ONLN) > 12 )); then
  echo 12
else
  exec /usr/bin/getconf "$@"
fi
LIMIT
cat > "$work/build" <<'BUILD'
#!/bin/bash
set -eu
umask 077
s=$(cd "$(dirname "$0")" && pwd -P)
cd "$s/root"
exec /usr/bin/env -i HOME="$s/home" CFFIXED_USER_HOME="$s/home" TMPDIR="$s/tmp/" \
  XDG_CACHE_HOME="$s/cache" PATH="$s/bin:$s/python/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 PYTHONNOUSERSITE=1 PIP_NO_INDEX=1 \
  PIP_FIND_LINKS="$s/wheels" PIP_DISABLE_PIP_VERSION_CHECK=1 GIT_CONFIG_NOSYSTEM=1 \
  DSH_NODE_IOS_CACHE="$s/cache" DSH_NODE_IOS_WORK="$s/work" \
  /bin/bash scripts/build-node-ios.sh "$@"
BUILD
chmod 700 "$work/build" "$work/bin/getconf"
# Fail during setup if the interpreter still resolves the original prefix.
env -i HOME="$work/home" TMPDIR="$work/tmp/" PATH=/usr/bin:/bin \
  "$work/python/bin/python3.12" -I -c 'import ensurepip, os, sys, venv
assert os.path.realpath(sys.base_prefix) == sys.argv[1]
assert all(p.startswith(sys.argv[1] + "/") for p in sys.path)' "$work/python"
trap - EXIT
printf '%s\n' "$work"
