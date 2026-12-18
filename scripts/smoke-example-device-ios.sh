#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -lt 2 || $# -gt 3 || ( $# -eq 3 && "${3}" != --verify-only ) ]]; then
  printf 'Usage: %s <physical-device-provisioning-UDID> <signed-Debug-DSHVerification.app> [--verify-only]\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
app="$2"
bundle_id=dev.dshruntime.verification

python3 - "$device" "$app" "$bundle_id" <<'PY'
from datetime import datetime, timezone
from fnmatch import fnmatchcase
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def query(arguments, message):
    try:
        result = subprocess.run(arguments, capture_output=True, check=False, timeout=30)
    except subprocess.TimeoutExpired:
        raise SystemExit(message) from None
    require(result.returncode == 0, message)
    return result.stdout


def bundle_info(bundle):
    try:
        return plistlib.loads((bundle / "Info.plist").read_bytes())
    except (OSError, plistlib.InvalidFileException):
        raise SystemExit("The app or an embedded extension has no readable Info.plist.") from None


def verify_profile(bundle, identifier, product, required_groups, device, host_team=None):
    require((bundle / "embedded.mobileprovision").is_file(),
            f"{product} has no embedded development profile.")
    try:
        entitlements = plistlib.loads(query(["codesign", "-d", "--entitlements", ":-", str(bundle)],
                                           f"Could not read {product} signing entitlements."))
        profile = plistlib.loads(query(["security", "cms", "-D", "-i", str(bundle / "embedded.mobileprovision")],
                                       f"Could not decode the {product} profile."))
    except plistlib.InvalidFileException:
        raise SystemExit(f"{product} has invalid signing material.") from None

    grants = profile.get("Entitlements", {})
    identity = entitlements.get("application-identifier", "")
    team = entitlements.get("com.apple.developer.team-identifier")
    require(team and team == grants.get("com.apple.developer.team-identifier") and
            team in profile.get("TeamIdentifier", []) and (host_team is None or team == host_team),
            f"{product} and its profile must belong to the host's signing team.")
    require(any(identity == f"{prefix}.{identifier}" for prefix in profile.get("ApplicationIdentifierPrefix", [])) and
            fnmatchcase(identity, grants.get("application-identifier", "")),
            f"{product} signature and profile must cover its bundle ID.")
    require(grants.get("get-task-allow") is True and (host_team is not None or entitlements.get("get-task-allow") is True),
            f"{product} requires development signing.")

    groups = entitlements.get("com.apple.security.application-groups", [])
    group_grants = grants.get("com.apple.security.application-groups", [])
    require(required_groups.issubset(groups), f"{product} signature is missing a required App Group.")
    require(all(any(fnmatchcase(group, pattern) for pattern in group_grants) for group in groups),
            f"{product} profile does not cover all its signed App Groups.")
    with tempfile.TemporaryDirectory(prefix="dsh-signature-") as temporary:
        prefix = str(Path(temporary) / "signer-")
        query(["codesign", "-d", f"--extract-certificates={prefix}", str(bundle)],
              f"Could not verify the {product} signing certificate.")
        leaf = Path(prefix + "0")
        require(leaf.is_file() and leaf.read_bytes() in profile.get("DeveloperCertificates", []),
                f"{product} signer is not authorized by its profile.")
    expiration = profile.get("ExpirationDate")
    require(expiration is not None and expiration.replace(tzinfo=timezone.utc) > datetime.now(timezone.utc),
            f"The {product} development profile has expired.")
    require(device.casefold() in {target.casefold() for target in profile.get("ProvisionedDevices", [])},
            f"The physical iPhone is not listed in the {product} profile.")
    return team


device, path, bundle_id = sys.argv[1:]
require(re.fullmatch(r"(?:[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}|[0-9A-Fa-f]{40})", device),
        "Use the physical device's provisioning UDID.")
app = Path(path).resolve()
info = bundle_info(app)
require(info.get("CFBundleIdentifier") == bundle_id and info.get("CFBundleSupportedPlatforms") == ["iPhoneOS"],
        "The app must be the iPhoneOS DSH Verification build.")
query(["codesign", "--verify", "--deep", "--strict", str(app)], "The app has no valid code signature.")

extensions = []
host_groups = set()
group_by_extension = {
    f"{bundle_id}.mini-app-widget": f"group.{bundle_id}.mini-app",
    f"{bundle_id}.share-inbox": f"group.{bundle_id}.share-inbox",
}
for extension in sorted((app / "PlugIns").glob("*.appex")):
    info_extension = bundle_info(extension)
    identifier = info_extension.get("CFBundleIdentifier", "")
    require(identifier.startswith(bundle_id + ".") and info_extension.get("CFBundleSupportedPlatforms") == ["iPhoneOS"],
            "An embedded extension does not belong to the iPhoneOS verification app.")
    group = group_by_extension.get(identifier)
    groups = {group} if group else set()
    host_groups.update(groups)
    extensions.append((extension, identifier, groups))
team = verify_profile(app, bundle_id, "DSH Verification", host_groups, device)
for extension, identifier, groups in extensions:
    verify_profile(extension, identifier, identifier, groups, device, host_team=team)

executable = info.get("CFBundleExecutable", "")
require(executable == "DSHVerification", "Unexpected verification app executable.")
require((app / "Engine/main.mjs").is_file() and (app / "Frameworks/NodeMobile.framework/NodeMobile").is_file(),
        "The verification app is missing its embedded engine or NodeMobile framework.")
binaries = (app / executable, app / (executable + ".debug.dylib"))
require(any(binary.is_file() and b"--dsh-device-runtime-smoke" in binary.read_bytes() for binary in binaries),
        "The app does not include the Debug device runtime fixture.")
PY

if [[ "${3:-}" == --verify-only ]]; then
  printf '%s\n' 'Development signature, embedded profile, device coverage and runtime fixture verified.'
  exit 0
fi

run_id="$(uuidgen)"
out="$root/.artifacts/device-runtime-$run_id"
mkdir -p "$out"
if ! xcrun devicectl device install app --device "$device" "$app" >/dev/null 2>&1; then
  printf '%s\n' 'The device could not install the verification app. Check Device Hub and Developer Mode.' >&2
  exit 1
fi

for phase in create resume; do
  if ! xcrun devicectl device process launch --device "$device" --terminate-existing "$bundle_id" -- \
    --dsh-device-runtime-smoke "$run_id" --dsh-device-runtime-phase "$phase" >/dev/null 2>&1; then
    printf 'The device could not launch the %s phase.\n' "$phase" >&2
    exit 1
  fi
  report="$out/$phase.json"
  deadline=$((SECONDS + 90))
  while (( SECONDS < deadline )); do
    if xcrun devicectl device copy from --device "$device" --domain-type appDataContainer \
      --domain-identifier "$bundle_id" --source "Documents/DSHDeviceRuntimeSmoke/$run_id/$phase.json" \
      --destination "$report" --timeout 8 >/dev/null 2>&1; then break; fi
    sleep 2
  done
  if [[ ! -s "$report" ]]; then
    printf 'The device did not publish the %s report.\n' "$phase" >&2
    exit 1
  fi
  python3 - "$report" "$run_id" "$phase" <<'PY'
import json
from pathlib import Path
import sys

path, run_id, phase = sys.argv[1:]
report = json.loads(Path(path).read_text())
if report.get("schemaVersion") != 1 or report.get("runID") != run_id or report.get("phase") != phase:
    raise SystemExit(f"Unexpected {phase} report schema or identity.")
print(json.dumps(report, sort_keys=True))
checks = {
    "embeddedNode", "workspaceRead", "workspaceBounds", "persistedJournal",
    "engineWorkspaceBound", "scopeClosed", "deviceLoopbackModel",
}
if phase == "create":
    checks.update({"streamedFirstTurn", "deniedNativeTool", "approvedNativeTool", "sessionTrash"})
else:
    checks.update({"resumedAfterRestart", "persistedStreamedTranscript", "continuedWithPersistedContext"})
if report.get("passed") is not True or any(report.get("checks", {}).get(name) is not True for name in checks):
    raise SystemExit(f"The {phase} device runtime checks failed.")
PY
done
printf 'Device runtime reports: %s\n' "$out"
