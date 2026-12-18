#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || -z "$1" || -e "$1" || -L "$1" || ( $# -eq 2 && ( -z "$2" || -e "$2" || -L "$2" ) ) ]]; then
  printf 'Usage: %s <new-official-cli-directory> [new-official-headless-directory]\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
lock="$root/engine/upstream-lock.json"
version="$(node -p 'require(process.argv[1]).version' "$lock")"
cache="${DSH_IOS_OFFICIAL_CLI_CACHE:-$root/.artifacts/dsh-official-cli-cache}/$version"
mkdir -p "$cache"
cache="$(cd "$cache" && pwd)"
work="$(mktemp -d "$(dirname "$destination")/.official-cli.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fetch() {
  local package="$1" digest url
  digest="$(node -p 'require(process.argv[1]).npm[process.argv[2]].sha256' "$lock" "$package")"
  url="$(node -p 'require(process.argv[1]).npm[process.argv[2]].url' "$lock" "$package")"
  local file="$cache/$package.tgz"
  if [[ ! -f "$file" ]]; then
    [[ "${DSH_IOS_OFFICIAL_CLI_OFFLINE:-0}" != 1 ]] || { printf 'Missing cached %s archive.\n' "$package" >&2; exit 1; }
    (
      download="$(mktemp "$cache/.$package.XXXXXX")"
      trap 'rm -f "$download"' EXIT
      curl --disable --proto '=https' --fail --silent --show-error --max-time 45 "$url" -o "$download"
      printf '%s  %s\n' "$digest" "$download" | shasum -a 256 -c
      mv -f "$download" "$file"
    )
  fi
  printf '%s  %s\n' "$digest" "$file" | shasum -a 256 -c
}

fetch dsh
fetch dsh-base
fetch dsh-headless

staged="$work/OfficialCLI"
mkdir -p "$staged/launcher" "$work/home"
cp "$root/tooling/official-dsh-cli/"{package.json,package-lock.json} "$staged/"
npm_args=(--registry https://registry.npmjs.org --ignore-scripts --omit=optional --no-bin-links --no-fund --no-audit)
if [[ "${DSH_IOS_OFFICIAL_CLI_OFFLINE:-0}" == 1 ]]; then npm_args+=(--offline); fi
(cd "$staged" && npm ci "${npm_args[@]}")

tar -xzf "$cache/dsh.tgz" -C "$staged/launcher" --strip-components=1 \
  package/package.json package/LICENSE package/lib/bin.js package/lib/bin-W6I3O0EG.js \
  package/lib/dump-config-BIgqN_wN.js package/lib/dump-config-DV6RfqSc.js package/lib/profile-boot-CNviJeja.js
for layer in dsh-base dsh-headless; do
  bundle="$staged/node_modules/@deepseek-ai/$layer"
  mkdir "$bundle"
  tar -xzf "$cache/$layer.tgz" -C "$bundle" --strip-components=1 \
    package/package.json package/cordis.patch.yml package/LICENSE
done

entry="$staged/launcher/lib/bin.js"
[[ "$(node "$entry" --version)" == "$version" ]]
[[ "$(node "$entry" --help)" == *'Usage: dsh'* ]]
output="$(DSH_HOME="$work/home" node "$entry" --profile headless --dump-default-config)"
[[ "$output" == *'@deepseek-ai/dsh-base'* && "$output" == *'@deepseek-ai/dsh-headless'* ]]
printf 'Official dsh %s diagnostics verified.\n' "$version"
if [[ $# -eq 2 ]]; then
  headless="$work/OfficialHeadless"
  mkdir "$headless"
  tar -xzf "$cache/dsh-headless.tgz" -C "$headless" --strip-components=1 \
    package/package.json package/LICENSE package/lib/index.js package/lib/json-stream-Dc3g2Bl1.js
  patch -f -F 0 -d "$headless" -p1 < "$root/tooling/official-dsh-cli/headless-ios.patch"
  cp "$root/tooling/official-dsh-cli/headless-ios.patch" "$headless/"
  mv "$headless" "$2"
fi
mv "$staged" "$destination"
