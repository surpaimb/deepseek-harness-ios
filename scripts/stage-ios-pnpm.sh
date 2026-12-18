#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 || -z "$1" || -e "$1" || -L "$1" ]]; then
  printf 'Usage: %s <new-offline-package-directory>\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cache="${DSH_IOS_PNPM_CACHE:-$root/.artifacts/pnpm-cli-11.28.5}"
archive_sha=1ef4e447a68713656064f3f174c0f44719960a043a3fe2299169d08cf1dbf8ee
mkdir -p "$cache"
cache="$(cd "$cache" && pwd)"
archive="$cache/pnpm.tgz"
work="$(mktemp -d "$(dirname "$destination")/.offline-pnpm.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if [[ ! -f "$archive" ]]; then
  [[ "${DSH_IOS_PNPM_OFFLINE:-0}" != 1 ]] || { printf 'The cached pnpm archive is missing.\n' >&2; exit 1; }
  curl --disable --proto '=https' --fail --silent --show-error --max-time 60 \
    'https://registry.npmjs.org/pnpm/-/pnpm-11.28.5.tgz' -o "$work/pnpm.tgz"
  printf '%s  %s\n' "$archive_sha" "$work/pnpm.tgz" | shasum -a 256 -c
  cp "$work/pnpm.tgz" "$archive"
fi
printf '%s  %s\n' "$archive_sha" "$archive" | shasum -a 256 -c
tar -xzf "$archive" -C "$work"

staged="$work/OfflinePackages"
mkdir -p "$staged/cli/bin" "$staged/cli/dist" "$staged/profiles/spdx-licenses"
cp "$work/package/bin/pnpm.mjs" "$staged/cli/bin/"
cp "$work/package/dist/"{pnpm.mjs,worker.js,pnpmrc} "$staged/cli/dist/"
cp "$work/package/"{package.json,LICENSE} "$staged/cli/"
cp "$root/tooling/offline-pnpm/"{package.json,pnpm-lock.yaml} "$staged/profiles/spdx-licenses/"
cp "$root/tooling/offline-pnpm/NOTICES.md" "$staged/"
while IFS= read -r -d '' license; do
  relative="${license#"$work/package/dist/"}"
  mkdir -p "$staged/cli/licenses/$(dirname "$relative")"
  cp "$license" "$staged/cli/licenses/$relative"
done < <(find "$work/package/dist" -type f -iname 'license*' -print0)

project="$work/project"
mkdir -p "$project"
cp "$staged/profiles/spdx-licenses/"* "$project/"
cli="$staged/cli/bin/pnpm.mjs"
store="$cache/spdx-store"
if [[ "${DSH_IOS_PNPM_OFFLINE:-0}" != 1 ]]; then
  CI=true node "$cli" --dir "$project" install --frozen-lockfile --prod --no-optional --ignore-scripts \
    --store-dir "$store" --config.registry=https://registry.npmjs.org --reporter=append-only
fi
# The v11 content and index are portable. pnpm's project registry points back to host work directories.
[[ -d "$store/v11/files" && ! -L "$store/v11/files" && -f "$store/v11/index.db" && ! -L "$store/v11/index.db" ]]
shipped_store="$staged/profiles/spdx-licenses/store"
mkdir -p "$shipped_store/v11"
cp -R "$store/v11/files" "$shipped_store/v11/"
cp "$store/v11/index.db" "$shipped_store/v11/"
symbolic_links="$(find "$staged" -type l -print)"
if [[ -n "$symbolic_links" ]]; then
  printf 'The staged offline pnpm resources contain a symbolic link.\n' >&2
  exit 1
fi

# Offline install writes its own project backlink, so verify a disposable copy of the shipped store.
probe="$work/offline-proof"
probe_store="$work/offline-proof-store"
mkdir -p "$probe"
cp "$staged/profiles/spdx-licenses/"{package.json,pnpm-lock.yaml} "$probe/"
cp -R "$shipped_store" "$probe_store"
CI=true node "$cli" --dir "$probe" install --offline --frozen-lockfile --prod --no-optional --ignore-scripts \
  --store-dir "$probe_store" --config.trust-lockfile=true \
  --config.package-import-method=copy --reporter=append-only
assets="$probe/node_modules/spdx-license-ids"
printf '%s  %s\n' \
  '64ece3b6c73f6dcd0bfbf5e34cd3608e2ae6b01e7885419cdb3a36a60572d075' "$assets/index.json" \
  '29c9e630daa0adc09dec96ddeb6f81d1046210e81824bebda6486250450fb130' "$assets/deprecated.json" | shasum -a 256 -c
mv "$staged" "$destination"
