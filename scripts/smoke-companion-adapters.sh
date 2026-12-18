#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
case $# in
  0) lima="" ;;
  2) [[ "$1" == "--codex-via-lima" && "$2" == /* && -x "$2" ]] || exit 2
     lima="$2" ;;
  *) printf 'Usage: %s [--codex-via-lima /absolute/path/to/limactl]\n' "$0" >&2; exit 2 ;;
esac

if [[ "$(uname -s)" != "Darwin" || "$(node --version)" != "v24.23.0" ]]; then
  printf '%s\n' "Use macOS and Node.js 24.23.0 for this fixture." >&2
  exit 2
fi
node_bin="$(command -v node)"
node_path="$(dirname "$node_bin"):/usr/bin:/bin"
mkdir -p "$repo/.artifacts"
result="$(mktemp -d "$repo/.artifacts/acp-check.XXXXXX")"
fixture="$(mktemp -d "$repo/.artifacts/acp-tmp.XXXXXX")"
printf 'Logs: %s\n' "$result"
guest_started=0
cleanup() {
  if [[ "$guest_started" == "1" ]] &&
     ! env LIMA_HOME="$fixture/vm" "$lima" stop acp >> "$result/lima.log" 2>&1; then
    printf 'Guest stop failed. Fixture retained at %s\n' "$fixture" >&2
    return
  fi
  rm -rf -- "$fixture"
}
trap cleanup EXIT

install_fixture() {
  local target="$1"
  shift
  mkdir -p "$target"
  cp "$repo/Examples/CompanionAdapters/package.json" "$repo/Examples/CompanionAdapters/package-lock.json" "$target/"
  touch "$fixture/npm-global.conf"
  ( cd "$target" && /usr/bin/env -i PATH="$node_path" npm ci --ignore-scripts --no-fund --no-audit \
    --userconfig=/dev/null --globalconfig="$fixture/npm-global.conf" --cache="$fixture/npm-cache" \
    --registry=https://registry.npmjs.org "$@" ) >> "$result/install.log" 2>&1
}

install_fixture "$fixture/host"
codex_ssh=""
if [[ -n "$lima" ]]; then
  if [[ "$(uname -m)" != "arm64" ]]; then
    printf '%s\n' "The private Codex fixture requires an Apple Silicon host." >&2
    exit 2
  fi
  node_archive="node-v24.23.0-linux-arm64.tar.xz"
  /usr/bin/curl -q --fail --silent --show-error --location --max-time 90 \
    "https://nodejs.org/dist/v24.23.0/$node_archive" -o "$fixture/$node_archive"
  ( cd "$fixture" && printf '%s  %s\n' '2887a787e600588c0bac69748f8544b5627aff1e6957634225e6f59940297d7b' "$node_archive" |
    shasum -a 256 -c - ) >> "$result/install.log"
  install_fixture "$fixture/linux" --os=linux --cpu=arm64 --libc=glibc
  mkdir "$fixture/vm"
  guest_started=1
  ( cd "$fixture" && env LIMA_HOME="$fixture/vm" "$lima" start --name=acp --vm-type=vz --cpus=2 --memory=2 \
    --disk=5 --plain --containerd=none --tty=false --timeout=5m \
    --set '.mounts = [] | .ssh.forwardAgent = false | .propagateProxyEnv = false' template:debian-12 ) > "$result/lima.log" 2>&1
  codex_ssh="$fixture/vm/acp/ssh.config"
  guest_ssh=(/usr/bin/ssh -F "$codex_ssh" -T -o BatchMode=yes -o IdentitiesOnly=yes -o IdentityAgent=none -o StrictHostKeyChecking=yes lima-acp)
  "${guest_ssh[@]}" 'umask 077; mkdir -p /tmp/dsh-codex-probe; tar -C /tmp/dsh-codex-probe -xJf -' < "$fixture/$node_archive"
  /usr/bin/tar --no-xattrs -C "$fixture/linux" --exclude node_modules/@anthropic-ai \
    --exclude node_modules/@agentclientprotocol/claude-agent-acp -cf - node_modules |
    "${guest_ssh[@]}" 'umask 077; tar -C /tmp/dsh-codex-probe -xf -'
fi

DSH_ACP_ADAPTER_FIXTURE="$fixture/host" DSH_ACP_CODEX_SSH_CONFIG="$codex_ssh" \
  "$node_bin" --test "$repo/engine/test/companion.test.mjs" | tee "$result/report.log"
