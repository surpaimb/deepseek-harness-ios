#!/usr/bin/env python3
"""Read-only, offline preflight of NodeMobile or an unpacked npm iOS SDK."""

import argparse
from collections import Counter
import json
from pathlib import Path
import re
import sys

SLICE_NAMES = ("ios-arm64", "ios-arm64-simulator")
HOME_PREFIXES = ("/Users/", "/home/")
BUILD_PREFIXES = (
    "/var/folders/", "/Volumes/", "/private/tmp/", "/tmp/dsh-", "/var/tmp/",
    "/.artifacts/", "/DerivedData/", "/Applications/Xcode", "/opt/homebrew/",
    "/Library/Developer/CommandLineTools/",
)


def path_pattern(prefixes):
    # Matching between the first and last ASCII characters also covers either
    # byte order in UTF-16. Never print the matched string or the binary path.
    return re.compile(b"|".join(re.escape(sep.join(bytes([c]) for c in p.encode("ascii")))
                               for p in prefixes for sep in (b"", b"\0")))


HOME_PATH = path_pattern(HOME_PREFIXES)
BUILD_PATH = path_pattern(BUILD_PREFIXES)
LICENSE_FILE = re.compile(r"^(?:licen[cs]e|copying|copyright|unlicense)(?:$|[._-])", re.I)
SUPPLEMENTS = {
    "@aws-sdk/credential-provider-http@3.972.91": "Apache-2.0.txt",
    "@aws-sdk/credential-provider-login@3.972.96": "Apache-2.0.txt",
    "@aws-sdk/nested-clients@3.998.7": "Apache-2.0.txt",
    "clean-git-ref@2.0.1": "Apache-2.0.txt",
    "@earendil-works/pi-ai@1.9.0": "pi-1.9.0-MIT.txt",
    "@earendil-works/pi-schema@1.9.0": "pi-1.9.0-MIT.txt",
    "@earendil-works/pi-telemetry@1.9.0": "pi-1.9.0-MIT.txt",
    "@nodable/entities@3.1.0": "nodable-entities-3.1.0-MIT.txt",
    "minimisted@2.0.1": "MIT-terms.txt",
    "proxy-agent-negotiate@1.1.0": "MIT-terms.txt",
}
INLINE = {
    "@tokenizer/token@0.3.0": ["README.md"],
    "data-uri-to-buffer@4.0.1": ["README.md"],
    "diff3@0.0.3": ["diff3.js", "onp.js"],
}


def package_dirs(modules):
    """Walk actual npm installations, including nested dependencies and scopes."""
    for path in sorted(modules.iterdir()):
        if path.name.startswith("."):
            continue
        if path.is_symlink() or not path.is_dir():
            raise ValueError("unexpected npm layout")
        children = sorted(path.iterdir()) if path.name.startswith("@") else [path]
        for package in children:
            if package.is_symlink() or not package.is_dir():
                raise ValueError("unexpected scoped package")
            yield package
            nested = package / "node_modules"
            if nested.is_symlink():
                raise ValueError("unexpected npm link")
            if nested.exists():
                yield from package_dirs(nested)


def check_framework(framework):
    errors = Counter()
    for name in SLICE_NAMES:
        binary = framework / name / "NodeMobile.framework/NodeMobile"
        data = binary.read_bytes()
        if not data:
            raise ValueError("empty framework")
        homes = sum(1 for _ in HOME_PATH.finditer(data))
        builds = sum(1 for _ in BUILD_PATH.finditer(data))
        print(f"{name} home directory markers = {homes}, build directory markers = {builds}")
        if homes or builds:
            errors["slices containing local build paths"] += 1
    return errors


def check(sdk):
    errors = check_framework(sdk / "NodeMobile.xcframework")
    engine = sdk / "Sources/DSHLocalRuntime/Engine"
    notices = engine / "Licenses"
    source = Path(__file__).resolve().parents[1] / "docs/licenses/engine"
    for name in ("DeepSeek-Harness.txt", "DSH-iOS-Runtime-MIT.txt", "NodeMobile-LICENSE.txt",
                 "NodeMobile-Abseil.txt", "CPython-Wasm-3.13.2.txt", "THIRD_PARTY_NOTICES.md"):
        if not (notices / name).is_file() or not (notices / name).stat().st_size:
            errors["missing engine notices"] += 1
    quickjs = sdk / "Sources/DSHQuickJSPTC/QuickJSLicenses/QuickJS.txt"
    if not quickjs.is_file() or not quickjs.stat().st_size:
        errors["missing QuickJS license"] += 1

    lock = json.loads((engine / "package-lock.json").read_bytes())["packages"]
    installed = json.loads((engine / "node_modules/.package-lock.json").read_bytes())["packages"]
    seen = set()
    worker = set()
    counts = Counter()
    for tree in ("node_modules", "MCPStdio/node_modules"):
        for directory in package_dirs(engine / tree):
            counts[tree] += 1
            package = json.loads((directory / "package.json").read_bytes())
            if tree == "node_modules":
                relative = directory.relative_to(engine).as_posix()
                seen.add(relative)
                entry = lock.get(relative, {})
                if not entry.get("integrity") or any(entry.get(k) != package.get(k) for k in ("version", "license")):
                    errors["lock mismatch"] += 1
            package_id = package["name"] + "@" + package["version"]
            if tree == "MCPStdio/node_modules":
                worker.add(package_id)
            if any(LICENSE_FILE.match(f.name) and f.is_file() and f.stat().st_size for f in directory.iterdir()):
                counts["package-level notice"] += 1
            elif package_id in INLINE and all(b"Permission is hereby granted" in (directory / f).read_bytes()
                                              for f in INLINE[package_id]):
                counts["inline notice"] += 1
            elif package_id in SUPPLEMENTS:
                name = SUPPLEMENTS[package_id]
                staged = notices / "engine" / name
                if staged.is_file() and staged.read_bytes() == (source / name).read_bytes():
                    counts["supplemental notice"] += 1
                else:
                    errors["missing or changed supplemental notice"] += 1
            else:
                errors["unclassified package notice"] += 1
    if not installed or seen != set(installed):
        errors["installed npm tree differs from npm inventory"] += 1
    if worker != {"@modelcontextprotocol/server@2.2.0", "@modelcontextprotocol/core@2.2.0", "zod@4.6.7"}:
        errors["unexpected bundled MCP packages for this npm build"] += 1
    print("Package locations and notice checks", dict(counts))
    print("Findings", dict(errors))
    print("File presence does not certify license compliance. Review attributions separately.")
    return 1 if errors else 0


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("sdk", nargs="?", type=Path, help="extracted SDK built with npm and bundled stdio MCP")
    target.add_argument("--framework", type=Path, help="check both slices of NodeMobile.xcframework only")
    args = parser.parse_args()
    try:
        if args.framework:
            sys.exit(int(bool(check_framework(args.framework))))
        sys.exit(check(args.sdk))
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(f"Cannot inspect this SDK layout ({type(error).__name__}). Check the archive and build options.")
