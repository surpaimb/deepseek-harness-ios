#!/usr/bin/env bash
set -euo pipefail
if [[ $# -ne 1 ]]; then
  printf 'Usage: %s <simulator-UDID>\n' "$0" >&2
  exit 2
fi
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
device="$1"
scheme=DSHSkillPackageSmoke
bundle_id=dev.dshruntime.skill-package-manager-smoke
run_id="$(uuidgen)"
artifacts="$root/.artifacts/skill-manager-ios-$run_id"
mkdir -p "$artifacts"
printf 'Skill package manager artifacts: %s\n' "$artifacts"
example="$root/Examples/SkillPackageManagerSmoke"
cp "$example/"{project.yml,NodeBridge.h,SkillPackageApp.swift} "$artifacts/"
cp "$root/Examples/VerificationApp/App/VerificationPackagesSection.swift" "$artifacts/"
"$root/scripts/stage-ios-engine.sh" "$artifacts/Engine"
xcodegen generate --spec "$artifacts/project.yml" --project "$artifacts"
if ! xcodebuild -project "$artifacts/$scheme.xcodeproj" -scheme "$scheme" -derivedDataPath "$artifacts/build" \
    -destination 'generic/platform=iOS Simulator' -jobs 2 ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
    CODE_SIGNING_ALLOWED=NO build >"$artifacts/build.log" 2>&1; then
  tail -n 75 "$artifacts/build.log" >&2
  exit 1
fi

xcrun simctl bootstatus "$device" -b
xcrun simctl install "$device" "$artifacts/build/Build/Products/Debug-iphonesimulator/$scheme.app"
node "$example/publisher-fixture.mjs" "$artifacts/publisher" >"$artifacts/requests.log" 2>&1 &
fixture=$!
cleanup() {
  kill "$fixture" >/dev/null 2>&1 || true
  wait "$fixture" 2>/dev/null || true
  xcrun simctl uninstall "$device" "$bundle_id" >/dev/null 2>&1 || true
}
trap cleanup EXIT
deadline=$((SECONDS + 10))
until [[ -s "$artifacts/publisher" ]] || (( SECONDS >= deadline )); do sleep 1; done
{
  read -r port
  read -r key
} <"$artifacts/publisher"
SIMCTL_CHILD_DSH_SKILL_MANAGER_RUN="$run_id" SIMCTL_CHILD_DSH_SKILL_MANAGER_PORT="$port" \
  SIMCTL_CHILD_DSH_SKILL_MANAGER_KEY="$key" xcrun simctl launch "$device" "$bundle_id"
container="$(xcrun simctl get_app_container "$device" "$bundle_id" data)"
report="$container/Documents/skill-manager-$run_id.json"
deadline=$((SECONDS + 50))
until [[ -f "$report" ]] || (( SECONDS >= deadline )); do sleep 1; done
test -f "$report"
cp "$report" "$artifacts/report.json"
plutil -p "$artifacts/report.json"
[[ "$(plutil -extract passed raw -o - "$report")" == true ]]
for revision in 1 2 3; do
  for package in report-schema report-workflow; do
    [[ "$(rg -Fxc "/releases/$package-$revision.json" "$artifacts/requests.log")" == 1 ]]
  done
done
xcrun simctl io "$device" screenshot "$artifacts/package-manager.png"
