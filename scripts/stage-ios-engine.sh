#!/usr/bin/env bash
set -euo pipefail

runtime_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
node_license="${DSH_IOS_VENDOR_DIR:-$runtime_root/Vendor}/NodeMobile-LICENSE.txt"
node_abseil="$runtime_root/docs/licenses/NodeMobile-Abseil.txt"
node_release_dir="${DSH_IOS_NODE_RELEASE_DIR:-}"

if [[ "$(node -p process.version)" != v24.23.0 ]]; then
  printf '%s\n' 'Install Node.js 24.23.0 before staging the engine.' >&2
  exit 1
fi

pnpm_cli="${DSH_PNPM_EXECUTABLE:-pnpm}"

copy_pnpm_lock() {
  local target="$1" expected
  if [[ "$pnpm_cli" == */* ]]; then
    pnpm_cli="$(cd "$(dirname "$pnpm_cli")" && pwd)/$(basename "$pnpm_cli")"
  fi
  expected="$(node -p 'require(process.argv[1]).packageManager.slice("pnpm@".length)' "$runtime_root/engine/package.json")"
  if [[ "$("$pnpm_cli" --version)" != "$expected" ]]; then
    printf 'Use pnpm %s before staging the engine with pnpm.\n' "$expected" >&2
    exit 1
  fi
  cp "$runtime_root/engine/pnpm-lock.yaml" "$runtime_root/engine/pnpm-workspace.yaml" "$target/"
}

if [[ $# -eq 2 && "$1" == --prime-pnpm-store && -n "$2" ]]; then
  mkdir -p "$2"
  store="$(cd "$2" && pwd)"
  fetching="$(mktemp -d "${TMPDIR:-/tmp}/dsh-pnpm.XXXXXX")"
  trap 'rm -rf "$fetching"' EXIT
  copy_pnpm_lock "$fetching"
  cp "$runtime_root/engine/package.json" "$fetching/"
  (
    cd "$fetching"
    "$pnpm_cli" install --registry https://registry.npmjs.org --frozen-lockfile --prod --no-optional --ignore-scripts --store-dir "$store" --reporter=append-only
  )
  exit 0
fi

if [[ $# -ne 1 || -z "$1" ]]; then
  printf 'Usage: %s <new-engine-directory>\n' "$0" >&2
  printf '       %s --prime-pnpm-store <store-directory>\n' "$0" >&2
  exit 2
fi

parent="$(cd "$(dirname "$1")" && pwd)"
destination="$parent/$(basename "$1")"

if [[ -e "$destination" || -L "$destination" ]]; then
  printf 'Engine destination already exists: %s\n' "$destination" >&2
  exit 1
fi
if [[ -n "$node_release_dir" ]]; then
  python3 "$runtime_root/scripts/stage-digidem-node-ios.py" 24.20.0-0 "$node_release_dir" --verify-staged
  node_license="$node_release_dir/Licenses/NodeMobile-LICENSE.txt"
  node_abseil="$node_release_dir/Licenses/NodeMobile-Abseil.txt"
fi
if [[ ! -f "$node_license" ]]; then
  printf '%s\n' 'Build the pinned XCFramework before staging the engine.' >&2
  exit 1
fi

staging="$(mktemp -d "$parent/.dsh-engine.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
cp "$runtime_root"/engine/package*.json "$runtime_root"/engine/upstream-lock.json "$runtime_root"/engine/*.mjs "$staging/"
cp -R "$runtime_root/engine/execution" "$staging/execution"

if [[ -n "${DSH_ENGINE_PNPM_STORE:-}" ]]; then
  store="$(cd "$DSH_ENGINE_PNPM_STORE" && pwd)"
  copy_pnpm_lock "$staging"
  (
    cd "$staging"
    # OfficialHeadless resolves its upstream peer packages from the engine's node_modules.
    "$pnpm_cli" install --registry https://registry.npmjs.org --offline --frozen-lockfile --prod --no-optional --ignore-scripts \
      --config.public-hoist-pattern='@deepseek-ai/*' --store-dir "$store" --reporter=append-only
  )
  node - "$staging" <<'NODE'
const { readdirSync, realpathSync } = require('node:fs');
const { isAbsolute, join, relative, sep } = require('node:path');
const root = realpathSync(process.argv[2]);
for (const entry of readdirSync(root, { recursive: true, withFileTypes: true })) {
  if (!entry.isSymbolicLink()) continue;
  const path = join(entry.parentPath, entry.name);
  const target = relative(root, realpathSync(path));
  if (target === '..' || target.startsWith('..' + sep) || isAbsolute(target)) {
    throw new Error('pnpm placed an external filesystem link in the iOS engine bundle');
  }
}
NODE
else
  (
    cd "$staging"
    npm ci --registry https://registry.npmjs.org --omit=optional --ignore-scripts --no-bin-links --no-fund --no-audit
  )
fi
if [[ "${DSH_INCLUDE_OFFLINE_PNPM:-0}" == 1 ]]; then
  "$runtime_root/scripts/stage-ios-pnpm.sh" "$staging/OfflinePackages"
fi
if [[ "${DSH_INCLUDE_OFFICIAL_CLI:-0}" == 1 ]]; then
  "$runtime_root/scripts/stage-ios-dsh-cli.sh" "$staging/OfficialCLI" "$staging/OfficialHeadless"
  node --input-type=module -e '
    import { pathToFileURL } from "node:url";
    await import(pathToFileURL(process.argv[1]));
  ' "$staging/OfficialHeadless/lib/index.js"
fi
if [[ "${DSH_INCLUDE_DS_BOT_ROUTING:-0}" == 1 ]]; then
  "$runtime_root/scripts/stage-ios-ds-bot-routing.sh" "$staging/DSBotRouting"
fi
if [[ "${DSH_INCLUDE_REVIEWED_PLUGINS:-0}" == 1 ]]; then
  node "$runtime_root/scripts/stage-ios-reviewed-plugins.mjs" "$staging/ReviewedPlugins"
fi
if [[ "${DSH_INCLUDE_BUNDLED_MCP_STDIO:-0}" == 1 ]]; then
  node "$runtime_root/scripts/stage-ios-bundled-mcp.mjs" "$staging"
fi
node "$runtime_root/scripts/stage-ios-acp-mcp.mjs" "$staging"
# The iOS bundle uses JavaScript and Node built-ins. Reject desktop addons.
native_file="$(find "$staging" -type f \( -name '*.node' -o -name '*.dylib' -o -name '*.so' -o -name '*.dll' \) -print -quit)"
if [[ -n "$native_file" ]]; then
  printf 'Unexpected desktop addon: %s\n' "$native_file" >&2
  exit 1
fi

mkdir "$staging/Licenses"
cp "$runtime_root/LICENSE" "$staging/Licenses/DSH-iOS-Runtime-MIT.txt"
cp "$runtime_root/docs/licenses/DeepSeek-Harness.txt" "$node_license" "$staging/Licenses/"
cp "$node_abseil" "$staging/Licenses/"
# Additional terms for dependencies that omit a top-level license file.
cp -R "$runtime_root/docs/licenses/engine" "$staging/Licenses/engine"
cp "$runtime_root/THIRD_PARTY_NOTICES.md" "$staging/Licenses/"
if [[ -n "$node_release_dir" ]]; then
  cp "$node_release_dir/NodeMobile-release.json" "$staging/Licenses/"
fi
cp "$staging/node_modules/pngjs/LICENSE" "$staging/Licenses/pngjs.txt"
cp "$staging/node_modules/smol-toml/LICENSE" "$staging/Licenses/smol-toml.txt"
cp "$staging/node_modules/jpeg-js/LICENSE" "$staging/Licenses/jpeg-js.txt"
cp "$staging/node_modules/yaml/LICENSE" "$staging/Licenses/yaml.txt"
# just-bash 3.6.2 includes a WebAssembly build based on CPython 3.13.2.
cp "$runtime_root/docs/licenses/CPython-Wasm-3.13.2.txt" "$staging/Licenses/"
node -e 'require("node:fs").renameSync(process.argv[1], process.argv[2])' "$staging" "$destination"
