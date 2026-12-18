#!/usr/bin/env bash
set -euo pipefail

if [[ $# != 1 ]]; then
  printf 'Usage: %s <iOS 18.4 or later simulator UDID>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
example="$root/Examples/NativePermissionsSmoke"
base="$root/.artifacts/browser-upload-ui"
mkdir -p "$base"
report="$(mktemp -d "$base/run.XXXXXX")"
node "$root/Examples/VerificationApp/mock-model.mjs" 41757 > "$report/model.log" 2>&1 &
model_pid=$!
trap 'kill "$model_pid" >/dev/null 2>&1 || true; wait "$model_pid" 2>/dev/null || true' EXIT

for attempt in {1..40}; do
  if rg -q '^Simulator model endpoint: http://127\.0\.0\.1:41757$' "$report/model.log"; then break; fi
  if ! kill -0 "$model_pid" 2>/dev/null; then break; fi
  sleep 0.25
done
if ! rg -q '^Simulator model endpoint: http://127\.0\.0\.1:41757$' "$report/model.log"; then
  printf 'The upload fixture could not start. See %s.\n' "$report/model.log" >&2
  exit 1
fi

xcodegen generate --spec "$example/project.yml" --project "$example"
xcodebuild -project "$example/DSHNativePermissionsSmoke.xcodeproj" -scheme DSHNativePermissionsSmoke \
  -destination "platform=iOS Simulator,id=$1" -derivedDataPath "$base/build" \
  -resultBundlePath "$report/upload.xcresult" -parallel-testing-enabled NO \
  -only-testing:BrowserUploadSmokeTests CODE_SIGNING_ALLOWED=NO test | tee "$report/test.log"
printf 'Reports: %s\n' "$report"
