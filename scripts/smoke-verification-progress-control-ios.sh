#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ $# -lt 1 || $# -gt 3 || ( $# == 3 && "$3" != --home-widget && "$3" != --photo-albums &&
      "$3" != --deepseek-history && "$3" != --watch-unpaired && "$3" != --canvas-references &&
      "$3" != --conversation-share ) ]]; then
  printf 'Usage: %s <booted iOS simulator UDID> [Debug-simulator-app | --installed] [--home-widget | --photo-albums | --deepseek-history | --watch-unpaired | --canvas-references | --conversation-share]\n' "$0" >&2
  exit 2
fi
device="$1"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
example="$root/Examples/VerificationApp"
product="${2:-$root/.artifacts/verification-simulator/Build/Products/Debug-iphonesimulator/DSHVerification.app}"
mode="${3:-}"
bundle=dev.dshruntime.verification
test_bundle=dev.dshruntime.verification.progress-ui-tests
group=group.dev.dshruntime.verification.mini-app
files_provider=dev.dshruntime.workspace-files-provider
run="$(uuidgen | tr '[:upper:]' '[:lower:]')"
scope="verification-progress-$run"
suite="$bundle.progress-$run"
surface=control
checks_progress=true
watch_test=0
canvas_test=0
conversation_share_test=0
test_class=VerificationProgressControlUITests
test=testControlCenterRestoresThePersistedWorkspaceSession
result=SystemProgressControl
if [[ "$mode" == --home-widget ]]; then
  surface=widget
  test=testHomeScreenWidgetRestoresThePersistedWorkspaceSession
  result=SystemProgressWidget
elif [[ "$mode" == --photo-albums ]]; then
  surface=photos
  checks_progress=false
  test_class=VerificationPhotoAlbumsUITests
  test=testNormalConversationUsesOptInAndPerActionPhotosApproval
  result=SystemPhotoAlbums
elif [[ "$mode" == --deepseek-history ]]; then
  surface=deepseek-history
  checks_progress=false
  test_class=VerificationDeepSeekHistoryUITests
  test=testFilesPreviewSelectionAndOriginalBranchRemainSeparate
  result=SystemDeepSeekHistory
elif [[ "$mode" == --watch-unpaired ]]; then
  surface=watch-unpaired
  checks_progress=false
  watch_test=1
  test_class=VerificationWatchProfileUITests
  test=testWatchOptInActivatesOnlyTheUnpairedConnection
  result=SystemWatchProfile
elif [[ "$mode" == --canvas-references ]]; then
  surface=canvas-references
  checks_progress=false
  canvas_test=1
  test_class=VerificationCanvasReferencesUITests
  test=testSelectedCanvasLayersReachTheNormalDSHPrompt
  result=CanvasReferences
elif [[ "$mode" == --conversation-share ]]; then
  surface=conversation-share
  checks_progress=false
  conversation_share_test=1
  test_class=VerificationConversationShareUITests
  test=testSelectedSettledTurnsOpenTheSystemImageShareSheet
  result=ConversationShare
fi
artifacts="$root/.artifacts/verification-progress-$surface-$run"
mkdir -p "$artifacts"
printf 'Verification progress fixture: %s\n' "$artifacts"

installed="$(xcrun simctl get_app_container "$device" "$bundle" app)"
data="$(xcrun simctl get_app_container "$device" "$bundle" data)"
marker_name=DSHControlProgressFixture.json
if [[ "$surface" == photos ]]; then
  permissions="$(cd "$data/../../../../Library/TCC" && pwd -P)/TCC.db"
  [[ -f "$permissions" ]]
  permission_query="select 1 from access where client='$bundle' and service='kTCCServicePhotos';"
  prior="$(sqlite3 -readonly "$permissions" "$permission_query")"
  if [[ -n "$prior" ]]; then
    printf 'Use a simulator with no existing Photos permission choice for the verification App.\n' >&2
    exit 2
  fi
fi
if [[ "$surface" == deepseek-history ]] && xcrun simctl get_app_container "$device" "$files_provider" app >/dev/null 2>&1; then
  printf 'The existing Files provider fixture must be preserved. Use a separate simulator.\n' >&2
  exit 2
fi
if [[ -e "$data/Library/Application Support/$marker_name" ]] ||
  xcrun simctl get_app_container "$device" "$test_bundle.xctrunner" app >/dev/null 2>&1; then
  printf 'A progress test fixture is already active on this simulator.\n' >&2
  exit 2
fi

app="$installed"
watch_relative=PlugIns/DSHVerificationWatch.app
if [[ "$product" != --installed ]]; then
  [[ "$(plutil -extract CFBundleIdentifier raw -o - "$product/Info.plist")" == "$bundle" ]]
  app="$artifacts/Signed/DSHVerification.app"
  mkdir -p "$artifacts/Signed"
  shasum -a 256 "$product/DSHVerification" > "$artifacts/source-executable.sha256"
  cp -cR "$product" "$app"
  if [[ "$surface" == watch-unpaired ]]; then
    codesign --force --sign - --timestamp=none "$app/$watch_relative"
  fi
  codesign --force --sign - --timestamp=none --entitlements "$example/MiniAppWidget/Widget.entitlements" \
    "$app/PlugIns/DSHMiniAppWidget.appex"
  codesign --force --sign - --timestamp=none --entitlements "$example/ShareInboxExtension/Share.entitlements" \
    "$app/PlugIns/DSHVerificationShareInbox.appex"
  codesign --force --sign - --timestamp=none --entitlements "$example/MiniAppWidgetShared/Host.entitlements" "$app"
  shasum -a 256 -c "$artifacts/source-executable.sha256" > "$artifacts/source-unchanged.log"
fi
widget="$app/PlugIns/DSHMiniAppWidget.appex"
codesign --verify --strict --verbose=2 "$app" "$widget" > "$artifacts/signature.log" 2>&1
[[ -d "$app/Metadata.appintents" && -d "$widget/Metadata.appintents" ]]
if [[ "$surface" == watch-unpaired ]]; then
  watch="$app/$watch_relative"
  [[ "$(plutil -extract WKCompanionAppBundleIdentifier raw -o - "$watch/Info.plist")" == "$bundle" ]]
  codesign --verify --strict --verbose=2 "$watch" >> "$artifacts/signature.log" 2>&1
fi
if [[ "$product" != --installed ]]; then
  xcrun simctl install "$device" "$app"
  data="$(xcrun simctl get_app_container "$device" "$bundle" data)"
fi
support="$data/Library/Application Support"
marker="$support/$marker_name"
[[ ! -e "$marker" ]]

progress_snapshot() {
  local shared
  if ! shared="$(xcrun simctl get_app_container "$device" "$bundle" "$group" 2>/dev/null)" || [[ ! -d "$shared" ]]; then
    # Ad hoc simulator bundles can omit App Groups from simctl's registration view.
    shared="$(python3 - "$data" "$group" "$checks_progress" <<'PY'
import plistlib, sys
from pathlib import Path
root = Path(sys.argv[1]).parents[2] / "Shared" / "AppGroup"
matches = []
for metadata in root.glob("*/.com.apple.mobile_container_manager.metadata.plist"):
    try:
        identifier = plistlib.loads(metadata.read_bytes()).get("MCMMetadataIdentifier")
    except (OSError, plistlib.InvalidFileException):
        continue
    if identifier == sys.argv[2]:
        matches.append(metadata.parent)
if not matches and sys.argv[3] == "false":
    sys.exit(0)
if len(matches) != 1:
    raise SystemExit("Expected exactly one private simulator App Group for the progress fixture")
print(matches[0])
PY
)" || return 1
  fi
  if [[ -d "$shared" ]]; then printf '%s\n' "$shared/dsh-session-progress-v1.json"; fi
}
snapshot="$(progress_snapshot)"
fixture_root="$support/DSH/ProgressFixtures/$scope"
fixture_workspace="$support/$bundle/DSHWorkspaces/$scope"
[[ ! -e "$fixture_root" && ! -e "$fixture_workspace" && ! -e "$data/Library/Preferences/$suite.plist" ]]
runner="$example/WidgetUITests"
scheme=DSHMiniAppWidgetUITests
runner_build="${DSH_PROGRESS_UI_BUILD_DIR:-$root/.artifacts/mini-app-widget/system-runner}"
xcodegen generate --spec "$runner/project.yml" --project "$runner" > "$artifacts/runner-project.log"
xcodebuild -project "$runner/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$runner_build" \
  -destination "id=$device" -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO PRODUCT_BUNDLE_IDENTIFIER="$test_bundle" \
  build-for-testing > "$artifacts/runner-build.log" 2>&1
shopt -s nullglob
testruns=("$runner_build/Build/Products"/"$scheme"_*.xctestrun)
[[ ${#testruns[@]} == 1 ]]

fixture_pid=""
watch_pid=""
armed=false
provider_armed=false
cleanup() {
  local status=$? cleanup_status=0 file prior
  for file in "$watch_pid" "$fixture_pid"; do
    if [[ -n "$file" ]]; then kill "$file" 2>/dev/null || true; wait "$file" 2>/dev/null || true; fi
  done
  if [[ "$armed" == true ]]; then
    if [[ "$surface" == photos ]]; then
      xcrun simctl privacy "$device" reset photos "$bundle" > "$artifacts/photos-permission-reset.log" 2>&1 || cleanup_status=1
      prior="$(sqlite3 -readonly "$permissions" "$permission_query")" || cleanup_status=1
      [[ -z "$prior" ]] || cleanup_status=1
    fi
    xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
    if [[ -f "$marker" ]]; then unlink "$marker" || cleanup_status=1; fi
    if [[ "$checks_progress" == false && -z "$snapshot" ]]; then
      snapshot="$(progress_snapshot)" || cleanup_status=1
    fi
    if [[ -f "$artifacts/prior-snapshot.json" ]]; then
      cp -p "$artifacts/prior-snapshot.json" "$snapshot.$run" && mv -f "$snapshot.$run" "$snapshot" && \
        unlink "$artifacts/prior-snapshot.json" || cleanup_status=1
    elif [[ -f "$snapshot" ]]; then
      unlink "$snapshot" || cleanup_status=1
    fi
    python3 - "$fixture_root" "$fixture_workspace" "$data/Library/Preferences/$suite.plist" <<'PY' || cleanup_status=1
import shutil, sys
from pathlib import Path
for raw in sys.argv[1:3]:
    directory = Path(raw)
    if directory.is_symlink():
        raise RuntimeError("Unexpected symbolic link at the test scope")
    if directory.is_dir():
        shutil.rmtree(directory)
Path(sys.argv[3]).unlink(missing_ok=True)
PY
  fi
  if xcrun simctl get_app_container "$device" "$test_bundle.xctrunner" app >/dev/null 2>&1; then
    xcrun simctl uninstall "$device" "$test_bundle.xctrunner" || cleanup_status=1
  fi
  if [[ "$provider_armed" == true ]] && xcrun simctl get_app_container "$device" "$files_provider" app >/dev/null 2>&1; then
    xcrun simctl uninstall "$device" "$files_provider" || cleanup_status=1
  fi
  if [[ "$armed" == true ]]; then
    [[ ! -e "$marker" && ! -e "$fixture_root" && ! -e "$fixture_workspace" ]] || cleanup_status=1
    printf '{"passed":%s}\n' "$([[ $cleanup_status == 0 ]] && printf true || printf false)" > "$artifacts/cleanup.json"
  fi
  if [[ $cleanup_status != 0 ]]; then status=1; fi
  exit "$status"
}
trap cleanup EXIT

xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
if [[ -f "$snapshot" ]]; then cp -p "$snapshot" "$artifacts/prior-snapshot.json"; fi
armed=true
if [[ -f "$snapshot" ]]; then unlink "$snapshot"; fi

DSH_CANVAS_FIXTURE_PNG_PACKAGE="$app/Engine/node_modules/pngjs" \
  node --input-type=module - "$example/mock-model.mjs" > "$artifacts/model-port" 2> "$artifacts/model.log" <<'JS' &
import { pathToFileURL } from 'node:url';
const { startFixture } = await import(pathToFileURL(process.argv[2]).href);
const server = startFixture(0);
server.once('listening', () => process.stdout.write(`${server.address().port}\n`));
JS
fixture_pid=$!
for _ in {1..50}; do test -s "$artifacts/model-port" && break; sleep 0.1; done
port="$(cat "$artifacts/model-port")"
[[ "$port" =~ ^[0-9]+$ ]]
mkdir -p "$support"
printf '{"id":"%s","port":%s}\n' "$run" "$port" > "$marker"

if [[ "$canvas_test" == 1 ]]; then
  python3 - "$fixture_workspace/generated-images" <<'PY'
import struct, sys, zlib
from pathlib import Path

destination = Path(sys.argv[1])
destination.mkdir(parents=True, exist_ok=False)
edge = 96

def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

fixtures = {
    "3a568884-0889-47a1-9b03-83136b73b9ab": (255, 0, 0),
    "c6f75720-7ab0-4356-9384-3263c89145b0": (0, 0, 255),
    "1cf837ed-bbd5-40c2-820c-54ea421ef896": (255, 0, 255),
}
for identifier, color in fixtures.items():
    rows = (b"\x00" + bytes(color) * edge) * edge
    image = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", edge, edge, 8, 2, 0, 0, 0))
    image += chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
    (destination / f"{identifier}.png").write_bytes(image)
PY
fi

if [[ "$surface" == deepseek-history ]]; then
  files_app="${DSH_VERIFICATION_FILES_PROVIDER_APP:-}"
  if [[ -z "$files_app" ]]; then
    files_example="$root/Examples/WorkspaceFilesSmoke"
    files_products="$artifacts/FilesProvider"
    xcodegen generate --spec "$files_example/project.yml" --project "$files_example" > "$artifacts/files-project.log"
    xcodebuild -project "$files_example/DSHWorkspaceFilesSmoke.xcodeproj" -target DSHFilesProviderSmoke -sdk iphonesimulator \
      CONFIGURATION_BUILD_DIR="$files_products" OBJROOT="$artifacts/FilesProviderIntermediates" \
      ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO \
      build > "$artifacts/files-build.log" 2>&1
    files_app="$files_products/DSHFilesProviderSmoke.app"
  fi
  [[ "$(plutil -extract CFBundleIdentifier raw -o - "$files_app/Info.plist")" == "$files_provider" ]]
  provider_armed=true
  xcrun simctl install "$device" "$files_app"
  files_data="$(xcrun simctl get_app_container "$device" "$files_provider" data)"
  mkdir -p "$files_data/Documents"
  python3 - "$files_data/Documents/dsh-deepseek-${run:0:8}.zip" <<'PY'
import json, sys
from zipfile import ZipFile, ZIP_DEFLATED

day = "2026-10-12T08:51:04.125Z"
conversation = {
    "id": "branch-proof", "title": "Branch import proof", "inserted_at": day, "current_message_id": 2,
    "messages": [
        {"id": 1, "parent_id": None, "role": "USER", "status": "FINISHED", "inserted_at": day,
         "fragments": [{"type": "REQUEST", "content": "Remember the branch witness for next time."}]},
        *({"id": number, "parent_id": 1, "role": "ASSISTANT", "status": "FINISHED", "inserted_at": day,
           "fragments": [{"type": "RESPONSE", "content": "dsh-branch-proof-" + branch}]}
          for number, branch in [(2, "current"), (5, "selected"), (9, "unselected")]),
    ],
}
with ZipFile(sys.argv[1], "x", ZIP_DEFLATED) as archive:
    archive.writestr("manifest.json", json.dumps({"export_format_version": 3}))
    archive.writestr("chat_session_index.json", json.dumps([{"id": conversation["id"]}]))
    archive.writestr("chat_sessions/branch-proof.json", json.dumps(conversation))
PY
fi

if [[ "$checks_progress" == true ]]; then
  python3 -u - "$snapshot" > "$artifacts/progress.jsonl" <<'PY' &
import json, sys, time
from pathlib import Path
snapshot = Path(sys.argv[1])
last = None
while True:
    try:
        current = json.loads(snapshot.read_bytes())
        key = (current["routeID"], current["phase"])
        if key != last:
            print(json.dumps(current))
            last = key
    except (FileNotFoundError, KeyError, ValueError):
        pass
    time.sleep(0.025)
PY
  watch_pid=$!
fi

if ! TEST_RUNNER_DSH_VERIFICATION_PROGRESS_TAG="dsh-progress-$run" \
  TEST_RUNNER_DSH_VERIFICATION_PHOTO_TAG="${run:0:8}" \
  TEST_RUNNER_DSH_VERIFICATION_DEEPSEEK_TAG="${run:0:8}" \
  TEST_RUNNER_DSH_VERIFICATION_WATCH_TEST="$watch_test" \
  TEST_RUNNER_DSH_VERIFICATION_CANVAS_TEST="$canvas_test" \
  TEST_RUNNER_DSH_VERIFICATION_CONVERSATION_SHARE_TEST="$conversation_share_test" \
  xcodebuild -xctestrun "${testruns[0]}" \
  -destination "id=$device" -parallel-testing-enabled NO \
  "-only-testing:DSHMiniAppWidgetUITests/$test_class/$test" \
  -collect-test-diagnostics never -resultBundlePath "$artifacts/$result.xcresult" test-without-building \
  > "$artifacts/system-progress.log" 2>&1; then
  printf 'System UI test failed. See %s/system-progress.log\n' "$artifacts" >&2
  exit 1
fi

if [[ "$surface" == photos ]]; then
  printf 'The verification App exercised a synthetic Photos album. UI evidence: %s\n' "$artifacts"
  exit 0
fi
if [[ "$surface" == watch-unpaired ]]; then
  printf 'The generic iPhone app confirmed opt-in and the unpaired Watch state. Evidence: %s\n' "$artifacts"
  exit 0
fi
if [[ "$canvas_test" == 1 ]]; then
  printf 'The actual DSH prompt received the expected selected canvas pixels. Evidence: %s\n' "$artifacts"
  exit 0
fi
if [[ "$conversation_share_test" == 1 ]]; then
  printf 'The generic app opened the system image share sheet for selected conversation turns. Evidence: %s\n' "$artifacts"
  exit 0
fi
if [[ "$surface" == deepseek-history ]]; then
  python3 - "$fixture_root/Runtime/sessions" <<'PY' > "$artifacts/journals.json"
import json, sys
from pathlib import Path

root = Path(sys.argv[1])
files = sorted(root.glob("deepseek-*.session.json"))
assert len(files) == 2, len(files)
markers = ("current", "selected", "unselected")
persisted = set()
for path in files:
    journal = json.loads(path.read_text())
    assert journal["header"]["id"] + ".session.json" == path.name
    history = json.dumps(journal["events"])
    branch = "selected" if path.name.startswith("deepseek-branch-") else "current"
    assert [item for item in markers if "dsh-branch-proof-" + item in history] == [branch]
    assert "Restored DeepSeek branch: " + branch in history
    persisted.add(branch)
assert persisted == {"current", "selected"}
print(json.dumps({"passed": True, "separateJournals": True, "continuedBranches": sorted(persisted)}))
PY
  printf 'Files import and the two persisted DSH branches passed. Evidence: %s\n' "$artifacts"
  exit 0
fi

python3 - "$artifacts/progress.jsonl" "$fixture_root/CurrentSessionProgress-v1.json" "$scope" "$surface" <<'PY' > "$artifacts/lifecycle.json"
import json, sys, uuid
from pathlib import Path
observed = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
binding = json.loads(Path(sys.argv[2]).read_bytes())
phases = [entry["phase"] for entry in observed]
expected = {"running", "completed"}
if sys.argv[4] == "control":
    expected.update({"awaitingApproval", "interrupted"})
assert expected <= set(phases) and phases[-1] == "completed", phases
assert all(set(entry) == {"routeID", "phase", "updatedAt"} for entry in observed)
assert {entry["routeID"] for entry in observed} == {binding["routeID"]}
assert uuid.UUID(binding["routeID"]) != uuid.UUID(binding["sessionID"])
assert binding["accountID"] == sys.argv[3] == Path(binding["workspacePath"]).name
print(json.dumps({"passed": True, "phases": phases, "separateOpaqueRoute": True, "scopedBinding": True}))
PY
printf 'The system progress surface restored the local session. Lifecycle and UI evidence: %s\n' "$artifacts"
