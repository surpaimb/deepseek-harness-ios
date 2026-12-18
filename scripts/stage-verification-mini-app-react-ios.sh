#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
destination="$root/Vendor/ReactMiniAppAssets"
cache="${DSH_MINI_APP_ASSET_CACHE:-$root/.artifacts/mini-app-react-assets-final}"

verify() {
    python3 -I - "$1" <<'PY'
import hashlib
import json
from pathlib import Path
import sys

directory = Path(sys.argv[1])
hashes = {
    "compiler.js": "25dea3d75d5520997527b07db14ef153bc28683511f19b326ce9c3f8de37dd6c",
    "react.js": "921095f45561c7cd0fd7899a555ea520b122a2cce123ace2dc4c71cecbd6af66",
}
versions = {
    "react": "18.3.1",
    "react-dom": "18.3.1",
    "scheduler": "0.23.2",
    "sucrase": "3.35.1",
}
try:
    assert directory.is_dir() and not directory.is_symlink()
    paths = list(directory.rglob("*"))
    assert len(paths) <= 64 and all(not path.is_symlink() for path in paths)
    manifest = json.loads((directory / "bundle.json").read_text())
    expected = {"bundle.json", *hashes}
    assert all(any(pkg["name"] == name and pkg["version"] == version
                   for pkg in manifest["packages"]) for name, version in versions.items())
    for package in manifest["packages"]:
        assert package["files"]
        for notice in package["files"]:
            relative = Path(notice)
            assert relative.parts[0] == "Licenses" and ".." not in relative.parts
            assert notice not in expected
            expected.add(notice)
    assert {path.relative_to(directory).as_posix() for path in paths if path.is_file()} == expected
    for name, digest in hashes.items():
        payload = (directory / name).read_bytes()
        assert hashlib.sha256(payload).hexdigest() == digest
        assert manifest["outputs"][name] == {"sha256": digest, "bytes": len(payload)}
except (AssertionError, KeyError, OSError, IndexError, TypeError, ValueError):
    sys.exit(1)
PY
}

if verify "$destination"; then
    printf '%s\n' 'React Mini App compiler assets are already staged.'
    exit 0
fi

mkdir -p "$root/.artifacts" "$root/Vendor"
work="$(mktemp -d "$root/Vendor/.react-mini-app-stage.XXXXXX")"
trap 'rm -rf "$work"' EXIT
staged="$work/ReactMiniAppAssets"
if verify "$cache"; then
    cp -R "$cache" "$staged"
else
    bash "$root/scripts/build-mini-app-react-assets.sh" "$staged"
fi
verify "$staged"

if [[ -e "$destination" || -L "$destination" ]]; then
    backup="$(mktemp -d "$root/.artifacts/previous-mini-app-stage.XXXXXX")"
    mv "$destination" "$backup/ReactMiniAppAssets"
    if ! mv "$staged" "$destination"; then
        mv "$backup/ReactMiniAppAssets" "$destination"
        exit 1
    fi
else
    mv "$staged" "$destination"
fi
printf 'React Mini App compiler assets staged in %s\n' "$destination"
