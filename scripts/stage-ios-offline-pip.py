#!/usr/bin/env python3
"""Stage the pinned upstream pip source and reviewed iOS device wheels."""

import argparse
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
import re
import shutil
import stat
import tempfile
import zipfile


spec = spec_from_file_location("staging", Path(__file__).with_name("stage-ios-python-packages.py"))
staging = module_from_spec(spec)
spec.loader.exec_module(staging)


def stage(lock_path, ensurepip, cache, destination, fetch_missing, fallback_cache=None):
    if destination.exists() or destination.is_symlink():
        raise ValueError("Offline pip staging destination must be new")
    lock = staging.read_lock(lock_path)
    packages = lock["packages"]
    if len(packages) > 8 or any(not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", package["name"]) for package in packages):
        raise ValueError("Invalid reviewed offline package identifiers")
    pip = lock["pip"]
    distribution = f"pip-{pip['version']}.dist-info"
    with tempfile.TemporaryDirectory(dir=destination.parent, prefix=".offline-pip-") as temporary:
        work = Path(temporary)
        pip_wheel = work / pip["wheel"]
        with (ensurepip / pip["wheel"]).open("rb") as source:
            staging.copy_and_verify(source, pip_wheel, pip["sha256"])
        bundled = work / "OfflinePip"
        library = bundled / "lib"
        library.mkdir(parents=True)
        with zipfile.ZipFile(pip_wheel) as upstream:
            for member in upstream.infolist():
                parts = member.filename.rstrip("/").split("/")
                if member.is_dir():
                    continue
                mode = stat.S_IFMT(member.external_attr >> 16)
                if (mode not in (0, stat.S_IFREG) or parts[0] not in ("pip", distribution) or
                        any(part in ("", ".", "..") or "\\" in part for part in parts)):
                    raise ValueError(f"Unexpected pip wheel member: {member.filename}")
                if parts[-1].endswith(".exe") and parts[:3] == ["pip", "_vendor", "distlib"]:
                    continue
                if parts[-1].endswith(staging.NATIVE_SUFFIXES + (".pth", ".pyc", ".pyo")):
                    raise ValueError(f"Unsupported pip wheel member: {member.filename}")
                output = library.joinpath(*parts)
                output.parent.mkdir(parents=True, exist_ok=True)
                with upstream.open(member) as source, output.open("xb") as target:
                    shutil.copyfileobj(source, target)

        wheelhouse = bundled / "wheels"
        wheelhouse.mkdir()
        installed_paths = set()
        total_bytes = 0
        for package in packages:
            wheel = wheelhouse / package["wheel"]
            cached = cache / wheel.name
            alternate = fallback_cache / wheel.name if fallback_cache else None
            existing = cached if cached.is_file() else alternate
            if existing is not None and existing.is_file():
                with existing.open("rb") as source:
                    staging.copy_and_verify(source, wheel, package["sha256"])
            elif fetch_missing:
                opener = staging.build_opener(staging.NoRedirect())
                with opener.open(package["url"], timeout=30) as source:
                    staging.copy_and_verify(source, wheel, package["sha256"])
                cache.mkdir(parents=True, exist_ok=True)
                with tempfile.NamedTemporaryFile(dir=cache, prefix=".wheel-", delete=False) as file:
                    partial = Path(file.name)
                try:
                    shutil.copyfile(wheel, partial)
                    partial.replace(cached)
                finally:
                    partial.unlink(missing_ok=True)
            else:
                raise ValueError(f"Missing reviewed wheel in offline wheelhouse: {cached}")
            size = wheel.stat().st_size
            if size > 128 * 1024:
                raise ValueError(f"Reviewed workspace wheel is too large: {wheel.name}")
            total_bytes += size
            if total_bytes > 512 * 1024:
                raise ValueError("Reviewed workspace wheels exceed the shared import size limit")
            staging.inspect_wheel(wheel, package, installed_paths, independent=True)
            with zipfile.ZipFile(wheel) as reviewed:
                licenses = [name for name in reviewed.namelist() if not name.endswith("/") and
                            (".dist-info/licenses/" in name or name.endswith(".dist-info/LICENSE"))]
                if not licenses:
                    raise ValueError(f"Missing license in reviewed wheel {wheel.name}")
                notices = bundled / "Licenses"
                if package["name"] != "idna":
                    notices /= package["name"]
                notices.mkdir(parents=True, exist_ok=True)
                for license_member in licenses:
                    with (notices / Path(license_member).name).open("xb") as notice:
                        notice.write(reviewed.read(license_member))
        shutil.copyfile(lock_path, bundled / "Lock.json")
        bundled.rename(destination)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lock", type=Path)
    parser.add_argument("ensurepip", type=Path)
    parser.add_argument("cache", type=Path)
    parser.add_argument("destination", type=Path)
    parser.add_argument("--fetch", action="store_true")
    parser.add_argument("--fallback-wheelhouse", type=Path)
    args = parser.parse_args()
    try:
        stage(args.lock, args.ensurepip, args.cache, args.destination, args.fetch, args.fallback_wheelhouse)
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
        parser.exit(1, f"Could not stage offline iOS pip: {error}\n")


if __name__ == "__main__":
    main()
