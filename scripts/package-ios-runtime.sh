#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 || "$1" != *.tgz ]]; then
  printf 'Usage: %s <new-npm-package.tgz>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$(dirname "$1")"
destination="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
if [[ -e "$destination" || -L "$destination" ]]; then
  printf 'The runtime archive already exists: %s\n' "$destination" >&2
  exit 2
fi

framework="$root/Vendor/NodeMobile.xcframework"
node_version="$(node -p 'require(process.argv[1]).engines.node' "$root/engine/package.json")"
for entry in ios-arm64:IOS ios-arm64-simulator:IOSSIMULATOR; do
  slice="${entry%:*}"
  binary="$framework/$slice/NodeMobile.framework/NodeMobile"
  if [[ ! -f "$binary" ]]; then
    printf 'Build both NodeMobile slices with scripts/build-node-ios.sh --build. Missing %s.\n' "$slice" >&2
    exit 1
  fi
  if [[ "$(xcrun lipo -archs "$binary")" != arm64 ||
        "$(xcrun vtool -show-build "$binary" | awk '$1 == "platform" { print $2 }')" != "${entry#*:}" ]] ||
     ! /usr/bin/strings "$binary" | grep -Fx "v$node_version" >/dev/null; then
    printf 'The %s slice does not match the standard arm64 NodeMobile %s runtime.\n' "$slice" "$node_version" >&2
    exit 1
  fi
done

scratch="$(mktemp -d "$(dirname "$destination")/.dsh-ios-sdk.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
payload="$scratch/DSH-iOS"
adapter="$payload/Sources/DSHLocalRuntime"
npm_package="$scratch/npm"
mkdir -p "$adapter" "$payload/Runtime" "$npm_package"
cp "$root/distribution/npm/"{package.json,dsh-ios-runtime.mjs} "$npm_package/"
cp "$root/LICENSE" "$payload/LICENSE"
cp "$root/LICENSE" "$payload/Runtime/LICENSE"
cp "$root/LICENSE" "$npm_package/LICENSE"
cp "$root/Package.swift" "$payload/Runtime/"
cp -R "$root/Sources" "$root/Tests" "$payload/Runtime/"
cp -R "$framework" "$payload/"
cp "$root/distribution/ios/Package.swift" "$payload/Package.swift"
cp "$root/distribution/ios/DSHLocalRuntime.swift" "$adapter/"
cp "$root/docs/runtime-distribution-ios.md" "$payload/README.md"

DSH_IOS_NODE_RELEASE_DIR='' bash "$root/scripts/stage-ios-engine.sh" "$adapter/Engine"

revision="$(git -C "$root" rev-parse HEAD)"
node --input-type=module - "$payload" "$adapter/Engine" "$npm_package" "$revision" <<'JS'
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const [, , directory, engineDirectory, npmDirectory, sourceRevision] = process.argv;
const engine = JSON.parse(readFileSync(join(engineDirectory, 'package.json'), 'utf8'));
const sdk = JSON.parse(readFileSync(join(npmDirectory, 'package.json'), 'utf8'));
const harness = JSON.parse(readFileSync(
  join(engineDirectory, 'node_modules/@deepseek-ai/dsh-agent/package.json'),
  'utf8',
));
const versionLine = /^(\d+\.\d+)\.\d+(?:[-+]|$)/;
const sdkLine = versionLine.exec(sdk.version)?.[1];
const harnessLine = versionLine.exec(harness.version)?.[1];
if (!sdkLine || sdkLine !== harnessLine) {
  throw new Error(`${sdk.name} ${sdk.version} must share the major and minor versions of bundled DSH ${harness.version}.`);
}

const manifest = {
  schemaVersion: 1,
  sourceRevision,
  swiftProduct: 'DSHLocalRuntime',
  engineVersion: engine.version,
  deepSeekHarness: harness.version,
  nodeVersion: engine.engines.node,
  platforms: ['ios-arm64', 'ios-arm64-simulator'],
};
writeFileSync(join(directory, 'RuntimeManifest.json'), `${JSON.stringify(manifest, null, 2)}\n`);
JS

(
  cd "$payload"
  find . -type f -print0 | xargs -0 shasum -a 256 | LC_ALL=C sort > "$scratch/SHA256SUMS"
)
mv "$scratch/SHA256SUMS" "$payload/"
(
  cd "$scratch"
  COPYFILE_DISABLE=1 /usr/bin/zip -q -r -y -X "$npm_package/runtime.zip" DSH-iOS
)
cp "$root/docs/runtime-distribution-ios.md" "$npm_package/README.md"
npm_result="$(cd "$npm_package" && npm pack --ignore-scripts --json --pack-destination "$scratch")"
filename="$(node -p 'JSON.parse(process.argv[1])[0].filename' "$npm_result")"
node -e 'require("node:fs").linkSync(process.argv[1], process.argv[2])' "$scratch/$filename" "$destination"
shasum -a 256 "$destination"
