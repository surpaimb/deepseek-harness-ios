#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 || -z "$1" || -e "$1" || -L "$1" ]]; then
  printf 'Usage: %s <new-ds-bot-routing-directory>\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cache="${DSH_IOS_DS_BOT_CACHE:-$root/.artifacts/ds-bot-cache}"
archive_hash=b195b27a0256530905234fecfe3f85860bdd282a66ad5af3efc3b584d68aa2d6
module_hash=9a51a6c1fd95ab1cb3b5e91b6fc15177d771d5469309ec9c5ea437e45b2d5cb4
search_hash=5410240004c347d23cdd25314f22a24df060ee1e0e84cc030a6559854293358f
search_text_hash=599a1d76e4682da254ff76b19205fb430b8e4b4889bfccad7384daa0d1b37a70
mkdir -p "$cache"
cache="$(cd "$cache" && pwd)"
archive="$cache/ds-bot-0.4.7.tgz"
work="$(mktemp -d "$(dirname "$destination")/.ds-bot-routing.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if [[ ! -f "$archive" ]]; then
  [[ "${DSH_IOS_DS_BOT_OFFLINE:-0}" != 1 ]] || { printf 'The cached DS Bot archive is missing.\n' >&2; exit 1; }
  curl --disable --proto '=https' --fail --silent --show-error --max-time 45 \
    'https://registry.npmjs.org/ds-bot/-/ds-bot-0.4.7.tgz' -o "$work/ds-bot.tgz"
  printf '%s  %s\n' "$archive_hash" "$work/ds-bot.tgz" | shasum -a 256 -c
  cp "$work/ds-bot.tgz" "$archive"
fi
printf '%s  %s\n' "$archive_hash" "$archive" | shasum -a 256 -c
staged="$work/DSBotRouting"
mkdir "$staged"
tar -xOf "$archive" package/src/host/room-message.js > "$staged/room-message.mjs"
tar -xOf "$archive" package/src/host/group-search.js > "$staged/group-search.js"
tar -xOf "$archive" package/src/host/search-text.js > "$staged/search-text.js"
tar -xOf "$archive" package/LICENSE > "$staged/LICENSE"
tar -xOf "$archive" package/package.json > "$staged/upstream-package.json"
printf '%s\n' '{"private":true,"type":"module"}' > "$staged/package.json"
printf '%s  %s\n' "$module_hash" "$staged/room-message.mjs" | shasum -a 256 -c
printf '%s  %s\n' "$search_hash" "$staged/group-search.js" "$search_text_hash" "$staged/search-text.js" | shasum -a 256 -c
mv "$staged" "$destination"
