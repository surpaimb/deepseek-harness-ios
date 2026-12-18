#!/usr/bin/env python3
"""Stage reviewed pure-Python wheels in a new iOS App resource directory."""

import argparse
from email.parser import BytesParser
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unicodedata
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, build_opener
import zipfile


MAX_WHEEL_BYTES = 64 * 1024 * 1024
MAX_UNPACKED_BYTES = 256 * 1024 * 1024
NATIVE_SUFFIXES = (".so", ".pyd", ".dll", ".dylib", ".a", ".node", ".bundle", ".framework", ".exe")


def canonical_name(value):
    return re.sub(r"[-_.]+", "-", value).lower()


def read_lock(path):
    lock = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(lock, dict) or lock.get("schemaVersion") != 1:
        raise ValueError("Expected a version 1 Python package lock")
    python_version = lock.get("pythonVersion", "")
    packages = lock.get("packages")
    if (
        not isinstance(python_version, str)
        or not re.fullmatch(r"3\.\d+\.\d+", python_version)
        or not isinstance(packages, list)
        or not packages
    ):
        raise ValueError("The lock must specify a Python version and reviewed wheels")

    names = set()
    for item in packages:
        required = {"name", "version", "wheel", "sha256", "license"}
        if (
            not isinstance(item, dict)
            or not required <= item.keys()
            or item.keys() - required - {"url"}
            or not all(isinstance(value, str) and value for value in item.values())
        ):
            raise ValueError("Invalid entry in Python package lock")
        name, wheel = item["name"], item["wheel"]
        if (
            not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*", name)
            or canonical_name(name) in names
            or not re.fullmatch(r"[A-Za-z0-9_.-]+-py\d+(?:\.py\d+)*-none-any\.whl", wheel)
            or not re.fullmatch(r"[a-f0-9]{64}", item["sha256"])
        ):
            raise ValueError(f"Invalid or duplicate pure-Python wheel entry for {name!r}")
        names.add(canonical_name(name))
        if "url" in item:
            url = urlsplit(item["url"])
            if (
                url.scheme != "https"
                or not url.hostname
                or url.username is not None
                or url.password is not None
                or url.query
                or url.fragment
                or url.path.rsplit("/", 1)[-1] != wheel
            ):
                raise ValueError(f"Expected a direct HTTPS wheel URL for {name}")
    return lock


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def copy_and_verify(source, verified, expected_hash):
    digest = hashlib.sha256()
    size = 0
    with verified.open("wb") as output:
        while chunk := source.read(128 * 1024):
            size += len(chunk)
            if size > MAX_WHEEL_BYTES:
                raise ValueError(f"Wheel is too large: {verified.name}")
            digest.update(chunk)
            output.write(chunk)
    if digest.hexdigest() != expected_hash:
        raise ValueError(f"Wheel SHA-256 mismatch: {verified.name}")


def inspect_wheel(path, package, installed_paths, *, independent=False):
    with zipfile.ZipFile(path) as archive:
        members = archive.infolist()
        if sum(member.file_size for member in members) > MAX_UNPACKED_BYTES:
            raise ValueError(f"Wheel unpacked size is too large: {path.name}")
        local_paths = set()
        distributions = set()
        for member in members:
            filename = member.filename.rstrip("/")
            parts = filename.split("/")
            mode = stat.S_IFMT(member.external_attr >> 16)
            if (
                member.orig_filename != member.filename
                or any(part in ("", ".", "..") or "\\" in part or ":" in part for part in parts)
                or mode not in (0, stat.S_IFREG, stat.S_IFDIR)
                or parts[0].lower().endswith(".data")
                or any(part.lower().endswith(NATIVE_SUFFIXES) for part in parts)
                or parts[-1].lower().endswith((".pth", ".pyc", ".pyo"))
                or parts[-1].lower() in ("sitecustomize.py", "usercustomize.py")
            ):
                raise ValueError(f"Disallowed wheel member in {path.name}: {member.filename!r}")
            normalized = unicodedata.normalize("NFC", filename).casefold()
            if normalized in local_paths or normalized in installed_paths:
                raise ValueError(f"Conflicting wheel member: {member.filename!r}")
            local_paths.add(normalized)
            if not member.is_dir():
                installed_paths.add(normalized)
            if parts[0].endswith(".dist-info"):
                distributions.add(parts[0])

        if len(distributions) != 1:
            raise ValueError(f"Expected one distribution in {path.name}")
        distribution = distributions.pop()
        parser = BytesParser()
        wheel = parser.parsebytes(archive.read(f"{distribution}/WHEEL"))
        metadata = parser.parsebytes(archive.read(f"{distribution}/METADATA"))
        tags = wheel.get_all("Tag", [])
        if (
            wheel.get("Root-Is-Purelib", "").lower() != "true"
            or not tags
            or any(not re.fullmatch(r"py\d+-none-any", tag) for tag in tags)
            or canonical_name(metadata.get("Name", "")) != canonical_name(package["name"])
            or metadata.get("Version") != package["version"]
        ):
            raise ValueError(f"Wheel packaging or locked identity does not match: {path.name}")
        if independent and any(
            not re.fullmatch(r"""[^;]+;\s*extra\s*==\s*(["'])[A-Za-z0-9_-]+\1\s*""", requirement)
            for requirement in metadata.get_all("Requires-Dist", [])
        ):
            raise ValueError(f"Device catalog profiles must be independently installable: {path.name}")


def stage(lock, wheelhouse, destination, fetch_missing):
    if destination.exists() or destination.is_symlink():
        raise ValueError(f"Staging destination must be new: {destination}")
    destination.parent.mkdir(parents=True, exist_ok=True)
    if fetch_missing:
        wheelhouse.mkdir(parents=True, exist_ok=True)
    installed_paths = set()

    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".python-packages-") as temporary:
        work = Path(temporary)
        verified = work / "wheels"
        verified.mkdir()
        requirements = []
        for package in lock["packages"]:
            name = package["wheel"]
            cached = wheelhouse / name
            wheel = verified / name
            expected_hash = package["sha256"]
            if cached.is_file():
                with cached.open("rb") as source:
                    copy_and_verify(source, wheel, expected_hash)
            elif fetch_missing and "url" in package:
                with build_opener(NoRedirect()).open(package["url"], timeout=30) as source:
                    copy_and_verify(source, wheel, expected_hash)
                with tempfile.NamedTemporaryFile(dir=wheelhouse, prefix=".wheel-", delete=False) as temporary_cache:
                    pending_cache = Path(temporary_cache.name)
                try:
                    shutil.copyfile(wheel, pending_cache)
                    pending_cache.replace(cached)
                finally:
                    pending_cache.unlink(missing_ok=True)
            else:
                raise ValueError(f"Missing reviewed wheel in offline wheelhouse: {cached}")
            inspect_wheel(wheel, package, installed_paths)
            requirements.append(f"{package['name']} @ {wheel.as_uri()} --hash=sha256:{expected_hash}")

        requirement_file = work / "requirements.txt"
        requirement_file.write_text("\n".join(requirements) + "\n", encoding="utf-8")
        bundled = work / "packages"
        subprocess.run(
            [
                sys.executable, "-I", "-m", "pip", "--isolated", "--disable-pip-version-check",
                "install", "--no-index", "--no-deps", "--no-cache-dir", "--no-compile",
                "--only-binary=:all:", "--require-hashes", "--platform", "any",
                "--implementation", "cp", "--abi", "none", "--python-version", lock["pythonVersion"],
                "--target", str(bundled), "-r", str(requirement_file),
            ],
            env={**os.environ, "PIP_CONFIG_FILE": os.devnull},
            check=True,
        )
        # Retain the reviewed lock alongside the installed distribution metadata and licenses.
        (bundled / "DSHPythonPackages.lock.json").write_text(
            json.dumps(lock, sort_keys=True, indent=2) + "\n", encoding="utf-8"
        )
        bundled.rename(destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lock", type=Path)
    parser.add_argument("wheelhouse", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--fetch", action="store_true", help="Fetch missing wheels from their locked HTTPS URLs")
    args = parser.parse_args()
    try:
        stage(read_lock(args.lock), args.wheelhouse.resolve(), args.destination.absolute(), args.fetch)
    except (OSError, ValueError, KeyError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Could not stage Python packages: {error}\n")


if __name__ == "__main__":
    main()
