#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
revision=ca6f80ef534248d2f65c1b640656e3c9a270bfeb
sha=8c79d9c556186cb4192bf00d14427a099466e2e955ba5cffa4c338c23626766f
cache="${DSH_SWIFTTERM_CACHE:-$root/.artifacts/swiftterm-1.10.0}"
optional="$root/Optional/SwiftTermTerminal"
vendor="$optional/Vendor"
mkdir -p "$cache" "$vendor"
archive="$cache/swiftterm.tar.gz"
work="$(mktemp -d "$vendor/.swiftterm-stage.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if [[ ! -f "$archive" ]]; then
  if [[ "${DSH_SWIFTTERM_OFFLINE:-0}" == 1 ]]; then
    printf 'The pinned SwiftTerm archive is missing from the offline cache.\n' >&2
    exit 1
  fi
  curl --disable --proto '=https' --fail --silent --show-error --location --max-time 60 \
    "https://codeload.github.com/migueldeicaza/SwiftTerm/tar.gz/$revision" -o "$work/swiftterm.tar.gz"
  printf '%s  %s\n' "$sha" "$work/swiftterm.tar.gz" | shasum -a 256 -c
  mv "$work/swiftterm.tar.gz" "$archive"
fi
printf '%s  %s\n' "$sha" "$archive" | shasum -a 256 -c
tar -xzf "$archive" -C "$work"
upstream="$work/SwiftTerm-$revision"
destination="$vendor/SwiftTerm"
staged="$work/SwiftTerm"
mkdir -p "$staged/Sources"
cp -R "$upstream/Sources/SwiftTerm" "$staged/Sources/"
cp "$upstream/LICENSE" "$staged/"
cp "$optional/SwiftTermLibrary.swift" "$staged/Package.swift"
printf 'SwiftTerm v1.10.0\n%s\n%s\n' "$revision" "$sha" > "$staged/SourceRevision.txt"
if [[ -e "$destination" || -L "$destination" ]]; then
  if [[ -L "$destination" ]] ||
     ! cmp -s "$staged/Package.swift" "$destination/Package.swift" ||
     ! cmp -s "$staged/LICENSE" "$destination/LICENSE" ||
     ! cmp -s "$staged/SourceRevision.txt" "$destination/SourceRevision.txt" ||
     ! diff -qr "$staged/Sources" "$destination/Sources"; then
    printf 'The staged SwiftTerm library differs from the pinned archive.\n' >&2
    exit 1
  fi
else
  mv "$staged" "$destination"
fi
printf 'Prepared the SwiftTerm 1.10.0 library at %s\n' "$destination"
