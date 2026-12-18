#!/usr/bin/env bash
set -euo pipefail
umask 077

history=false
sessions=false
voice=false
bundled_mcp=false
runtime=false
case "${1:-}" in
  --runtime) runtime=true; shift ;;
  --history) history=true; shift ;;
  --session-features) sessions=true; shift ;;
  --voice) voice=true; shift ;;
  --bundled-mcp) bundled_mcp=true; shift ;;
esac

if [[ $# -lt 2 || $# -gt 3 ]] || { { $history || $sessions || $voice || $bundled_mcp || $runtime; } && [[ $# -ne 2 ]]; }; then
  printf 'Usage: %s <device-UDID> <0.2.0-sdk.tgz> [0.3.x-sdk.tgz]\n' "$0" >&2
  printf '       %s --history <device-UDID> <0.3.x-sdk.tgz>\n' "$0" >&2
  printf '       %s --session-features <device-UDID> <0.3.x-sdk.tgz>\n' "$0" >&2
  printf '       %s --voice <simulator-UDID> <0.3.x-sdk.tgz>\n' "$0" >&2
  printf '       %s --bundled-mcp <simulator-UDID> <0.3.x-sdk.tgz>\n' "$0" >&2
  printf '       %s --runtime <simulator-UDID> <0.3.x-with-bundled-mcp.tgz>\n' "$0" >&2
  printf '%s\n' 'Set DSH_SMOKE_PROFILE and DSH_SMOKE_SIGNER together to run on a physical device.' >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$root/Examples/DistributionSmoke"
device="$1"
archive_path() {
  printf '%s/%s\n' "$(cd "$(dirname "$1")" && pwd)" "$(basename "$1")"
}
baseline="$(archive_path "$2")"
candidate=""
if [[ $# -eq 3 ]]; then candidate="$(archive_path "$3")"; fi
mkdir -p "$root/.artifacts"
results="$(mktemp -d "$root/.artifacts/distribution-smoke.XXXXXX")"
printf 'Distribution smoke reports: %s\n' "$results"

bundle_id="dev.dshruntime.distribution-smoke.$(uuidgen | tr '[:upper:]' '[:lower:]')"
profile="${DSH_SMOKE_PROFILE:-}"
signer="${DSH_SMOKE_SIGNER:-}"
signed=false
platform=iphonesimulator
if [[ -n "$profile" || -n "$signer" ]]; then
  [[ -f "$profile" && -n "$signer" ]] || exit 2
  profile="$(archive_path "$profile")"
  signed=true
  platform=iphoneos
fi
if $voice && $signed; then printf '%s\n' 'The voice fixture requires a simulator.' >&2; exit 2; fi
if $bundled_mcp && $signed; then printf '%s\n' 'The bundled MCP fixture requires a simulator.' >&2; exit 2; fi
if $runtime && $signed; then printf '%s\n' 'The runtime fixture requires a simulator.' >&2; exit 2; fi
destination="id=$device"
if $signed; then destination="generic/platform=iOS"; fi
installed=false

cleanup() {
  if ! $installed; then return 0; fi
  if $signed; then
    xcrun devicectl device uninstall app --device "$device" "$bundle_id" --timeout 20 >>"$results/cleanup.log" 2>&1
  else
    xcrun simctl terminate "$device" "$bundle_id" >/dev/null 2>&1 || true
    xcrun simctl uninstall "$device" "$bundle_id" >>"$results/cleanup.log" 2>&1
  fi
}
trap cleanup EXIT

prepare() {
  local version="$1" archive="$2" project="$results/$1"
  local sdk="$project/node_modules/dsh-ios-runtime/SDK"
  mkdir -p "$project/Sources"
  cp -R "$fixture/StandaloneSDKProbe.xcodeproj" "$project/"
  cp "$fixture/Info.plist" "$project/"
  cp "$fixture/Probe.swift" "$fixture/StandaloneACPProbe.swift" "$fixture/StandaloneHistoryProbe.swift" "$fixture/StandaloneVoiceProbe.swift" \
    "$root/Examples/VerificationApp/App/DeviceRuntimeSmokeModel.swift" "$project/Sources/"
  (
    cd "$project"
    npm init --yes > "$results/$version-init.log"
    npm install --save-exact --no-fund --no-audit "$archive" > "$results/$version-install.log" 2>&1
    test -s "$sdk/Package.swift"
    npm ci --ignore-scripts --no-fund --no-audit > "$results/$version-locked-install.log" 2>&1
    ./node_modules/.bin/dsh-ios-runtime prepare >> "$results/$version-locked-install.log" 2>&1
  )
  cp "$project/package-lock.json" "$results/$version-host.lock.json"
  cp "$sdk/RuntimeManifest.json" "$results/$version-manifest.json"
  (cd "$sdk" && shasum -a 256 -c SHA256SUMS) > "$results/$version-checksums.log"
  if $runtime; then
    # Test the delivered Worker and framework without injecting any missing assets.
    test -s "$sdk/Sources/DSHLocalRuntime/Engine/MCPStdio/manifest.json"
    python3 "$root/scripts/check-ios-distribution.py" "$sdk" > "$results/preflight.txt"
  fi
  if $bundled_mcp; then
    local sdk_engine="$sdk/Sources/DSHLocalRuntime/Engine"
    if [[ ! -d "$sdk_engine/MCPStdio" ]]; then
      node "$root/scripts/stage-ios-bundled-mcp.mjs" "$sdk_engine" > "$results/$version-mcp-staging.log" 2>&1
    fi
    test -s "$sdk_engine/MCPStdio/manifest.json"
  fi
  local conditions=()
  if [[ "$version" == candidate ]]; then
    conditions+=("SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG DSH_DISTRIBUTION_SMOKE DSH_DISTRIBUTION_FEATURES")
  fi
  xcodebuild -project "$project/StandaloneSDKProbe.xcodeproj" -scheme StandaloneSDKProbe -configuration Debug \
    -destination "$destination" -derivedDataPath "$project/build" -jobs 3 ARCHS=arm64 \
    "PRODUCT_BUNDLE_IDENTIFIER=$bundle_id" CODE_SIGNING_ALLOWED=NO ENABLE_DEBUG_DYLIB=NO \
    COMPILER_INDEX_STORE_ENABLE=NO "${conditions[@]:+"${conditions[@]}"}" build > "$results/$version-build.log" 2>&1
  local app="$project/build/Build/Products/Debug-$platform/StandaloneSDKProbe.app"
  local engine="$app/dsh-ios_DSHLocalRuntime.bundle/Engine"
  test -f "$app/Frameworks/NodeMobile.framework/NodeMobile"
  test -f "$engine/main.mjs"
  node - "$sdk/RuntimeManifest.json" "$engine/node_modules/@deepseek-ai/dsh-agent/package.json" <<'JS'
const manifest = require(process.argv[2]);
const agent = require(process.argv[3]);
if (manifest.deepSeekHarness !== agent.version) throw new Error("Unexpected harness version in the app");
JS
  if $history; then python3 "$fixture/history-fixtures.py" "$app"; fi
  if $signed; then sign_app "$app" "$version"; fi
}

sign_app() {
  local app="$1" version="$2"
  local entitlements="$results/$version.entitlements.plist"
  python3 - "$profile" "$signer" "$device" "$bundle_id" "$entitlements" <<'PY'
from datetime import datetime, timezone
from fnmatch import fnmatchcase
from hashlib import sha1
from pathlib import Path
import plistlib, subprocess, sys

profile, signer, device, bundle, output = sys.argv[1:]
payload = plistlib.loads(subprocess.check_output(['security', 'cms', '-D', '-i', profile]))
grants = payload['Entitlements']
team = grants['com.apple.developer.team-identifier']
prefix = payload['ApplicationIdentifierPrefix'][0]
identity = f'{prefix}.{bundle}'
if (grants.get('get-task-allow') is not True or
    payload['ExpirationDate'].replace(tzinfo=timezone.utc) <= datetime.now(timezone.utc) or
    device.casefold() not in {value.casefold() for value in payload.get('ProvisionedDevices', [])} or
    not fnmatchcase(identity, grants['application-identifier']) or
    signer.upper() not in {sha1(value).hexdigest().upper() for value in payload.get('DeveloperCertificates', [])}):
    raise SystemExit('The development profile does not cover this device, signer and smoke bundle.')
Path(output).write_bytes(plistlib.dumps({
    'application-identifier': identity, 'com.apple.developer.team-identifier': team, 'get-task-allow': True,
}))
PY
  cp "$profile" "$app/embedded.mobileprovision"
  codesign -f -s "$signer" --timestamp=none "$app/Frameworks/NodeMobile.framework" > "$results/$version-sign.log" 2>&1
  codesign -f -s "$signer" --timestamp=none --entitlements "$entitlements" "$app" >> "$results/$version-sign.log" 2>&1
  codesign --verify --deep --strict "$app" >> "$results/$version-sign.log" 2>&1
}

install() {
  local app="$results/$1/build/Build/Products/Debug-$platform/StandaloneSDKProbe.app"
  installed=true
  if $signed; then
    xcrun devicectl device install app --device "$device" "$app" --timeout 120 >> "$results/launch.log" 2>&1
  else
    xcrun simctl bootstatus "$device" -b >> "$results/launch.log"
    xcrun simctl install "$device" "$app" >> "$results/launch.log"
  fi
}

run_phase() {
  local phase="$1" report="$results/$1.json" container deadline timeout=90
  if $signed; then
    local phase_log="$results/$phase-launch.log"
    if ! launch_device_phase "$phase" > "$phase_log" 2>&1; then
      # A terminate-and-launch can race CoreDevice's PID lookup on iOS.
      grep -q '10004' "$phase_log" || return 1
      sleep 2
      launch_device_phase "$phase" >> "$phase_log" 2>&1
    fi
  else
    xcrun simctl launch --terminate-running-process "$device" "$bundle_id" "$phase" >> "$results/launch.log"
    container="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"
    if [[ "$phase" == voice-background ]]; then
      local ready="$container/Documents/voice-background-ready"
      deadline=$((SECONDS + 20))
      while [[ ! -f "$ready" && ! -s "$container/Documents/$phase.json" ]] && (( SECONDS < deadline )); do sleep 1; done
      if [[ -f "$ready" ]]; then xcrun simctl launch "$device" com.apple.Preferences >> "$results/launch.log"; fi
    fi
  fi
  if [[ "$phase" == bundled-mcp ]]; then timeout=360; fi
  deadline=$((SECONDS + timeout))
  while (( SECONDS < deadline )); do
    if $signed; then
      if xcrun devicectl device copy from --device "$device" --domain-type appDataContainer \
        --domain-identifier "$bundle_id" --source "Documents/$phase.json" --destination "$report" --timeout 8 >/dev/null 2>&1; then break; fi
    elif [[ -s "$container/Documents/$phase.json" ]]; then
      cp "$container/Documents/$phase.json" "$report"
      break
    fi
    sleep 1
  done
  [[ -s "$report" ]] || { printf 'No report for %s\n' "$phase" >&2; return 1; }
  cat "$report"
  printf '\n'
  [[ "$(plutil -extract passed raw -o - "$report")" == true ]]
}

launch_device_phase() {
  local phase="$1"
  DEVICECTL_CHILD_DSH_DISTRIBUTION_PHASE="$phase" \
    xcrun devicectl device process launch --device "$device" --terminate-existing --timeout 20 "$bundle_id" "$phase"
}

if $history; then
  prepare candidate "$baseline"
  install candidate
  run_phase history-import
  run_phase history-replay
  imported="$(plutil -extract sessionID raw -o - "$results/history-import.json")"
  [[ "$imported" == "$(plutil -extract sessionID raw -o - "$results/history-replay.json")" ]]
  printf 'DeepSeek history distribution smoke passed.\n'
  exit 0
fi

if $sessions; then
  prepare candidate "$baseline"
  install candidate
  run_phase sessions-create
  run_phase sessions-reopen
  run_phase sessions-interrupt
  run_phase sessions-continue
  [[ "$(plutil -extract processID raw -o - "$results/sessions-interrupt.json")" != \
     "$(plutil -extract processID raw -o - "$results/sessions-continue.json")" ]]
  printf 'Session features distribution smoke passed.\n'
  exit 0
fi

if $voice; then
  prepare candidate "$baseline"
  install candidate
  xcrun simctl privacy "$device" revoke microphone "$bundle_id" >> "$results/launch.log"
  run_phase voice-playback
  run_phase voice-background
  printf 'Native speech distribution smoke passed.\n'
  exit 0
fi

if $bundled_mcp; then
  prepare candidate "$baseline"
  install candidate
  run_phase bundled-mcp
  printf 'Bundled stdio MCP distribution smoke passed.\n'
  exit 0
fi

if $runtime; then
  prepare candidate "$baseline"
  install candidate
  run_phase create
  created="$(plutil -extract sessionID raw -o - "$results/create.json")"
  for phase in resume features; do
    run_phase "$phase"
    [[ "$created" == "$(plutil -extract sessionID raw -o - "$results/$phase.json")" ]]
  done
  run_phase bundled-mcp
  printf 'Runtime distribution smoke passed.\n'
  exit 0
fi

prepare baseline "$baseline"
if [[ -n "$candidate" ]]; then prepare candidate "$candidate"; fi
install baseline
# An opt-in simulator-only case keeps the host workspace at a fixed path through
# app replacement, so the rollback result measures journal compatibility alone.
if [[ "${DSH_SMOKE_STABLE_SIM_WORKSPACE:-0}" == 1 ]]; then
  if $signed; then printf '%s\n' 'The stable-workspace fixture requires a simulator.' >&2; exit 2; fi
  container="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"
  mkdir -p "$container/Documents" "$results/workspace"
  ln -s "$results/workspace" "$container/Documents/workspace"
fi
run_phase create

if [[ -n "$candidate" ]]; then
  install candidate
  run_phase reject-resume

  if [[ "${DSH_SMOKE_STABLE_SIM_WORKSPACE:-0}" == 1 ]]; then
    install baseline
    run_phase rollback

    install candidate
  fi
  run_phase resume
  run_phase features
  created="$(plutil -extract sessionID raw -o - "$results/create.json")"
  for phase in reject-resume resume features rollback; do
    if [[ -f "$results/$phase.json" ]]; then
      [[ "$created" == "$(plutil -extract sessionID raw -o - "$results/$phase.json")" ]]
    fi
  done
else
  run_phase resume
  [[ "$(plutil -extract sessionID raw -o - "$results/create.json")" == "$(plutil -extract sessionID raw -o - "$results/resume.json")" ]]
fi
printf 'ACP distribution smoke passed.\n'
