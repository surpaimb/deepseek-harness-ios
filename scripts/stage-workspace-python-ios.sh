#!/usr/bin/env bash
set -euo pipefail
if [[ $# != 1 || -e "$1" ]]; then
  printf 'Usage: %s <new WorkspacePython resource directory>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
output="$1"
cache="${DSH_WORKSPACE_PYTHON_CACHE:-$root/.artifacts/python-workspace-pyodide}"
mkdir -p "$cache" "$(dirname "$output")"
temporary="$(mktemp -d "$(dirname "$output")/workspace-python.XXXXXX")"
trap 'if [[ -d "$temporary" ]]; then rm -r "$temporary"; fi' EXIT

fetch() {
  local name="$1" digest="$2" url="$3"
  if [[ ! -f "$cache/$name" ]]; then
    if [[ ${DSH_WORKSPACE_PYTHON_OFFLINE:-0} == 1 ]]; then
      printf 'Offline runtime cache is missing %s\n' "$name" >&2
      return 1
    fi
    curl --disable --proto '=https' --proto-redir '=https' --fail --silent --show-error --location \
      --max-time 120 "$url" -o "$temporary/$name"
    printf '%s  %s\n' "$digest" "$temporary/$name" | shasum -a 256 -c
    mv "$temporary/$name" "$cache/$name"
  fi
  printf '%s  %s\n' "$digest" "$cache/$name" | shasum -a 256 -c
}

fetch pyodide-314.0.8.tgz 9a52704e0ae5b07aaacb8e4fed9f1658e8024694a078695ea45ac79dee4cefcb \
  https://registry.npmjs.org/pyodide/-/pyodide-314.0.8.tgz
fetch Pyodide.txt 1f256ecad192880510e84ad60474eab7589218784b9a50bc7ceee34c2b91f1d5 \
  https://raw.githubusercontent.com/pyodide/pyodide/314.0.8/LICENSE
fetch CPython.txt b0e25a78cffb43f4d92de8b61ccfa1f1f98ecbc22330b54b5251e7b6ba010231 \
  https://raw.githubusercontent.com/python/cpython/v3.14.2/LICENSE
fetch Emscripten.txt 620a78084fc7ca97c0b5dea9abf891f3ffcadfdbf305276f099c9c4e12fc1d86 \
  https://raw.githubusercontent.com/emscripten-core/emscripten/5.0.3/LICENSE

python3 "$root/Optional/CPython/stage-runtime.py" "$cache/pyodide-314.0.8.tgz" "$temporary"
cp "$root/Optional/CPython/Resources/"* "$temporary/"
mkdir "$temporary/Licenses"
cp "$cache/Pyodide.txt" "$cache/CPython.txt" "$cache/Emscripten.txt" "$root/Optional/CPython/Source-notices.txt" "$temporary/Licenses/"
mv "$temporary" "$output"
printf 'Staged offline workspace Python at %s\n' "$output"
