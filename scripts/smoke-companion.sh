#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
root="$PWD"
if [[ "$(uname -s)" != Darwin || "$(node --version)" != v24.23.0 ]]; then
  echo 'Use macOS with Node.js 24.23.0 for the Swift companion smoke.' >&2
  exit 1
fi

scratch="$root/.artifacts/companion-swift"
package="$root/Examples/CompanionSmoke"
swift build --package-path "$package" --scratch-path "$scratch"
binary_dir="$(swift build --package-path "$package" --scratch-path "$scratch" --show-bin-path)"
bundle="$scratch/CompanionSmoke.app/Contents"
mkdir -p "$bundle/MacOS"
cp "$package/Info.plist" "$bundle/Info.plist"
cp "$binary_dir/CompanionSmoke" "$bundle/MacOS/CompanionSmoke"
DSH_SWIFT_COMPANION_SMOKE="$bundle/MacOS/CompanionSmoke" node --test engine/test/companion.test.mjs
