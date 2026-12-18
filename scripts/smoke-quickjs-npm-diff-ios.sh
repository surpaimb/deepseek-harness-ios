#!/usr/bin/env bash
set -euo pipefail

export DSH_QUICKJS_NPM_ALLOW_BOOT="${DSH_QUICKJS_NPM_ALLOW_BOOT:-1}"
exec "$(dirname "${BASH_SOURCE[0]}")/smoke-quickjs-npm-ios.sh" diff "$@"
