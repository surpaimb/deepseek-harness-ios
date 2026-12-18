#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: %s <new-asset-directory>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
if [[ -e "$destination" || -L "$destination" ]]; then
  printf 'React Mini App asset directory already exists.\n' >&2
  exit 1
fi

cache="${DSH_MINI_APP_NPM_CACHE:-$root/.artifacts/mini-app-react-npm-cache}"
mkdir -p "$root/.artifacts" "$cache"
cache="$(cd "$cache" && pwd)"
work="$(mktemp -d "$root/.artifacts/mini-app-react-build.XXXXXX")"
trap 'rm -rf "$work"' EXIT
cp "$root/tooling/mini-app-react/"{package.json,package-lock.json,build.mjs,compiler.mjs,react-runtime.mjs} "$work/"
flags=(--ignore-scripts --no-audit --no-fund --cache "$cache")
if [[ "${DSH_MINI_APP_OFFLINE:-0}" == 1 ]]; then flags+=(--offline); fi
(
  cd "$work"
  npm ci "${flags[@]}"
  node build.mjs "$work/assets"
)
mv "$work/assets" "$destination"
