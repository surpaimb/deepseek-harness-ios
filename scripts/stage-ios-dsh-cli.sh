#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 || -z "$1" || -e "$1" || -L "$1" || ( $# -eq 2 && ( -z "$2" || -e "$2" || -L "$2" ) ) ]]; then
  printf 'Usage: %s <new-official-cli-directory> [new-official-headless-directory]\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cache="${DSH_IOS_OFFICIAL_CLI_CACHE:-$root/.artifacts/dsh-official-cli-cache}"
mkdir -p "$cache"
cache="$(cd "$cache" && pwd)"
work="$(mktemp -d "$(dirname "$destination")/.official-cli.XXXXXX")"
trap 'rm -rf "$work"' EXIT

version=0.2.2-rc.5
fetch() {
  local package="$1" digest="$2"
  local file="$cache/$package.tgz"
  if [[ ! -f "$file" ]]; then
    [[ "${DSH_IOS_OFFICIAL_CLI_OFFLINE:-0}" != 1 ]] || { printf 'Missing cached %s archive.\n' "$package" >&2; exit 1; }
    curl --disable --proto '=https' --fail --silent --show-error --max-time 45 \
      "https://registry.npmjs.org/@deepseek-ai/$package/-/$package-$version.tgz" -o "$work/$package.tgz"
    printf '%s  %s\n' "$digest" "$work/$package.tgz" | shasum -a 256 -c
    cp "$work/$package.tgz" "$file"
  fi
  printf '%s  %s\n' "$digest" "$file" | shasum -a 256 -c
}

fetch dsh 67da5a3c458f46cd278e0eec6ad0e3a44e99fd13087c6f11a1b362268900a52c
fetch dsh-base 562f9909caf601b95105ccc18cd89888c69c3cae9cf76f310db59c09f699fba7
fetch dsh-headless ef46c188e7a8cb0c146b2909b4947d0389d568888496c534a9e5ba881738e250

staged="$work/OfficialCLI"
mkdir -p "$staged/launcher" "$work/home"
cp "$root/tooling/official-dsh-cli/"{package.json,package-lock.json} "$staged/"
npm_args=(--registry https://registry.npmjs.org --ignore-scripts --omit=optional --no-bin-links --no-fund --no-audit)
if [[ "${DSH_IOS_OFFICIAL_CLI_OFFLINE:-0}" == 1 ]]; then npm_args+=(--offline); fi
(cd "$staged" && npm ci "${npm_args[@]}")

tar -xzf "$cache/dsh.tgz" -C "$staged/launcher" --strip-components=1 \
  package/package.json package/LICENSE package/lib/bin.js package/lib/bin-CwxESKe-.js \
  package/lib/dump-config-DYSXukkc.js package/lib/dump-config-CKGOvlAq.js package/lib/profile-boot-QhDEDXsF.js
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
