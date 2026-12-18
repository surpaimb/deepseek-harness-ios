#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: %s <staging-directory>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="$1"
version=2026-06-04
archive_name="quickjs-$version.tar.xz"
archive_sha=b376e839b322978313d929fd20663b11ba58b75df5a46c126dd19ea2fa70ad2a
cache="$root/.artifacts/quickjs-$version"
archive="$cache/$archive_name"
mkdir -p "$cache" "$destination"
staging="$(mktemp -d "$cache/.stage.XXXXXX")"
trap 'rm -rf "$staging"' EXIT

if [[ ! -f "$archive" ]]; then
  curl --disable --proto '=https' --fail --silent --show-error --max-time 90 \
    "https://www.bellard.org/quickjs/$archive_name" -o "$staging/$archive_name"
  printf '%s  %s\n' "$archive_sha" "$staging/$archive_name" | shasum -a 256 -c
  mv "$staging/$archive_name" "$archive"
fi
printf '%s  %s\n' "$archive_sha" "$archive" | shasum -a 256 -c
tar xf "$archive" -C "$staging"
distribution="$staging/quickjs-$version"
mkdir -p "$destination/QuickJS" "$destination/QuickJSLicenses"
for file in quickjs.c cutils.c dtoa.c libregexp.c libunicode.c; do
  cp "$distribution/$file" "$destination/QuickJS/"
done
cp "$distribution/"*.h "$destination/QuickJS/"
cp "$distribution/LICENSE" "$destination/QuickJSLicenses/QuickJS.txt"
