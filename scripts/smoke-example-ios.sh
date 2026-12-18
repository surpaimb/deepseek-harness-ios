#!/usr/bin/env bash
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  printf '%s\n' "Usage: $0 <simulator-UDID> [path-to-Debug-iphonesimulator-app | --installed]" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
app="${2:-$root/.artifacts/verification-simulator/Build/Products/Debug-iphonesimulator/DSHVerification.app}"
bundle_id="dev.dshruntime.verification"
run_id="$(uuidgen | tr '[:lower:]' '[:upper:]')"
artifacts="$root/.artifacts/simulator-smoke/$run_id"
mkdir -p "$artifacts"

reuse_installed=false
if [[ "$app" == --installed ]]; then
  xcrun simctl bootstatus "$device" -b
  app="$(xcrun simctl get_app_container "$device" "$bundle_id" app)"
  reuse_installed=true
fi
if [[ ! -d "$app" ]]; then
  printf 'Build the Debug simulator app before running this smoke test: %s\n' "$app" >&2
  exit 1
fi
if [[ ! -s "$app/dsh-ios-runtime_DSHRuntime.bundle/PageController/PageController.js" ]]; then
  printf '%s\n' 'The app is missing the compiled Swift package browser resources. Clean the Xcode build and rebuild.' >&2
  exit 1
fi

if ! $reuse_installed; then
  xcrun simctl bootstatus "$device" -b
  xcrun simctl install "$device" "$app"
fi
container="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"
result_dir="$container/Documents/DSHSimulatorSmoke/$run_id"
fixture_dir="$artifacts/deepseek-fixture"
mkdir -p "$fixture_dir/chat_sessions/simulator-deepseek-history_files" "$result_dir"
printf '%s\n' '{"export_format_version":3}' > "$fixture_dir/manifest.json"
printf '%s\n' '[{"id":"simulator-deepseek-history"}]' > "$fixture_dir/chat_session_index.json"
printf '%s' 'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4AWOUr9f+v3CVHgMAD14DQ5ZR+rIAAAAASUVORK5CYII=' |
  /usr/bin/base64 -D > "$fixture_dir/chat_sessions/simulator-deepseek-history_files/park.png"
cat > "$fixture_dir/chat_sessions/simulator-deepseek-history.json" <<'EOF'
{
  "id": "simulator-deepseek-history",
  "title": "Synthetic park history",
  "inserted_at": "2026-10-12T08:51:03Z",
  "current_message_id": 2,
  "messages": [
    {"id":1,"parent_id":null,"role":"USER","status":"FINISHED","inserted_at":"2026-10-12T08:51:04Z",
     "fragments":[{"type":"REQUEST","content":"Remember the park name."},
        {"type":"FILE","files":[{"id":"synthetic-park-image","file_name":"park.png","file_size":74,"is_image":true,
          "export_path":"chat_sessions/simulator-deepseek-history_files/park.png"}]}]},
    {"id":2,"parent_id":1,"role":"ASSISTANT","status":"FINISHED","inserted_at":"2026-10-12T08:51:05Z",
     "fragments":[{"type":"THINK","content":"Record the park name."},{"type":"RESPONSE","content":"dsh-history-harborclock"}]}
  ]
}
EOF
(cd "$fixture_dir" && /usr/bin/zip -q "$result_dir/deepseek-export.zip" \
  manifest.json chat_session_index.json chat_sessions/simulator-deepseek-history.json \
  chat_sessions/simulator-deepseek-history_files/park.png)

node "$root/Examples/VerificationApp/mock-model.mjs" 0 "$result_dir/catalog-key" >"$artifacts/model.log" 2>&1 &
model_pid=$!
trap 'kill "$model_pid" >/dev/null 2>&1 || true; wait "$model_pid" 2>/dev/null || true' EXIT

port=""
deadline=$((SECONDS + 10))
while (( SECONDS < deadline )); do
  port="$(sed -n 's/^Simulator model endpoint: http:\/\/127\.0\.0\.1:\([0-9][0-9]*\)$/\1/p' "$artifacts/model.log")"
  if [[ -n "$port" ]]; then break; fi
  if ! kill -0 "$model_pid" 2>/dev/null; then break; fi
  sleep 1
done
if [[ -z "$port" ]]; then
  cat "$artifacts/model.log" >&2
  printf '%s\n' 'The local model fixture did not become ready.' >&2
  exit 1
fi

run_phase() {
  local phase="$1" report="$result_dir/$1.json" deadline
  xcrun simctl launch --terminate-running-process "$device" "$bundle_id" \
    --dsh-simulator-smoke "$phase" "$run_id" "$port"
  deadline=$((SECONDS + 120))
  while [[ ! -f "$report" ]] && (( SECONDS < deadline )); do sleep 1; done
  if [[ ! -f "$report" ]]; then
    printf 'No %s report after 120 seconds. Verify that the app was built in Debug.\n' "$phase" >&2
    return 1
  fi
  cp "$report" "$artifacts/$phase.json"
  cat "$report"
  printf '\n'
  [[ "$(plutil -extract passed raw -o - "$report")" == true ]]
}

run_phase create
for component_artifact in browser-activity.png browser-effects.json page-controller.json browser-files.json gallery-zip.json; do
  if [[ -f "$result_dir/$component_artifact" ]]; then
    cp "$result_dir/$component_artifact" "$artifacts/$component_artifact"
  fi
done
run_phase resume
run_phase interrupt
xcrun simctl terminate "$device" "$bundle_id"
run_phase recover
run_phase scope
run_phase image
run_phase image-resume

created="$(plutil -extract sessionID raw -o - "$artifacts/create.json")"
for phase in resume interrupt recover; do
  session="$(plutil -extract sessionID raw -o - "$artifacts/$phase.json")"
  if [[ -z "$created" || "$created" != "$session" ]]; then
    printf 'The ACP session changed during %s.\n' "$phase" >&2
    exit 1
  fi
done
image_session="$(plutil -extract sessionID raw -o - "$artifacts/image.json")"
restored_image_session="$(plutil -extract sessionID raw -o - "$artifacts/image-resume.json")"
[[ -n "$image_session" && "$image_session" == "$restored_image_session" ]]
printf 'iOS simulator ACP smoke passed. Reports: %s\n' "$artifacts"
