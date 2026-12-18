#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  printf 'Usage: %s <simulator-UDID with the full verification app installed>\n' "$0" >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_project="$root/Examples/VerificationApp/WidgetUITests"
artifacts="$root/.artifacts/mini-app-catalog-ui/$(uuidgen)"
runner="$root/.artifacts/mini-app-widget/runner"
scheme=DSHMiniAppWidgetUITests
mkdir -p "$artifacts"
xcrun simctl get_app_container "$1" dev.dshruntime.verification app >/dev/null

node "$root/Examples/MiniAppSmoke/mock-catalog.mjs" > "$artifacts/fixture.log" 2>&1 &
fixture_pid=$!
trap 'kill "$fixture_pid" >/dev/null 2>&1 || true; wait "$fixture_pid" 2>/dev/null || true' EXIT
deadline=$((SECONDS + 10))
until [[ -s "$artifacts/fixture.log" ]] || (( SECONDS >= deadline )); do sleep 1; done
read -r port publisher_key < "$artifacts/fixture.log"
[[ "$port" =~ ^[0-9]+$ && -n "$publisher_key" ]]

xcodegen generate --spec "$test_project/project.yml" --project "$test_project" > "$artifacts/project.log"
if ! TEST_RUNNER_DSH_MINI_APP_UI_ENDPOINT="http://127.0.0.1:$port/catalog/mini-apps.json" \
     TEST_RUNNER_DSH_MINI_APP_UI_KEY="$publisher_key" \
     xcodebuild -project "$test_project/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$runner" \
       -destination "platform=iOS Simulator,id=$1" -parallel-testing-enabled NO \
       -only-testing:"$scheme/MiniAppCatalogUITests/testCatalogFromStudioInstallsAndOpens" \
       -resultBundlePath "$artifacts/catalog.xcresult" CODE_SIGNING_ALLOWED=NO test > "$artifacts/test.log" 2>&1; then
  tail -n 55 "$artifacts/test.log" >&2
  exit 1
fi
[[ "$(rg -c '^GET /catalog/packages/1\.json$' "$artifacts/fixture.log")" == 1 ]]
if rg -q '^GET /catalog-escape$' "$artifacts/fixture.log"; then
  printf 'A Mini App made an unexpected network request. Logs: %s\n' "$artifacts" >&2
  exit 1
fi
printf 'Verification app catalog UI passed. Reports: %s\n' "$artifacts"
