#!/usr/bin/env python3
"""Stage a pinned upstream Digidem iOS release outside the default Vendor build."""

import argparse
import hashlib
import json
import plistlib
import re
import shutil
import stat
import subprocess
import tempfile
import urllib.request
import zipfile
from pathlib import Path
from urllib.parse import urlsplit


VERSION = "24.20.0-0"
COMMIT = "9011fa4364d33b6f5e05d1408051b7e08ffb8dae"
TAG_OBJECT = "70447acd478211e76d98c843447d1ab99057d799"
ASSET = f"nodejs-mobile-ios-{VERSION}.zip"
ARCHIVE_URL = f"https://github.com/digidem/nodejs-mobile/releases/download/v{VERSION}/{ASSET}"
ARCHIVE_BYTES = 39_273_752
ARCHIVE_SHA = "f97c5f368f5982fdc062b0f97d96d7696f94dbaf286fbd0d3c515b596088bca8"
LICENSE_URL = f"https://raw.githubusercontent.com/digidem/nodejs-mobile/{COMMIT}/LICENSE"
LICENSE_SHA = "c373dabed995013e091b1908996a69a1647ef19d400e6c1fd4b7fb06d8bc0f66"
LICENSE_BYTES = 158_804
SLICES = {
    "ios-arm64": ("IOS", "5093375239cf3866725be9ce5aaa84bfd104fe3378ead52bdc94085e3e512ceb"),
    "ios-arm64-simulator": ("IOSSIMULATOR", "50c4eda605b6db1c9b13b3acf6015b2a860308341f2824de87bfdad14d723255"),
}


class ReleaseRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        parsed = urlsplit(newurl)
        if parsed.scheme != "https" or parsed.hostname != "release-assets.githubusercontent.com":
            raise ValueError("Unexpected redirection from immutable GitHub release")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def checked_file(source, url, destination, bytes_expected, sha_expected):
    request = urllib.request.Request(url, headers={"User-Agent": "dsh-ios-release-staging"})
    stream = source.open("rb") if source else urllib.request.build_opener(ReleaseRedirect()).open(request, timeout=30)
    digest = hashlib.sha256()
    count = 0
    with stream, destination.open("xb") as output:
        while chunk := stream.read(128 * 1024):
            count += len(chunk)
            if count > bytes_expected:
                raise ValueError(f"Unexpected byte count for {destination.name}")
            digest.update(chunk)
            output.write(chunk)
    if count != bytes_expected or digest.hexdigest() != sha_expected:
        raise ValueError(f"The pinned release digest or byte count did not match {destination.name}")


def extract_release(path, root):
    with zipfile.ZipFile(path) as archive:
        members = archive.infolist()
        if len(members) != 158 or sum(member.file_size for member in members) != 128_511_046:
            raise ValueError("Unexpected full iOS release ZIP layout")
        names = set()
        for member in members:
            name = member.filename.rstrip("/")
            parts = name.split("/")
            mode = member.external_attr >> 16
            if (member.orig_filename != member.filename or name.casefold() in names or member.flag_bits & 1 or
                    parts[0] not in ("NodeMobile.xcframework", "include") or
                    any(not re.fullmatch(r"[A-Za-z0-9._-]+", part) or part in (".", "..") for part in parts) or
                    stat.S_IFMT(mode) not in (0, stat.S_IFDIR if member.is_dir() else stat.S_IFREG)):
                raise ValueError("Unexpected member in the pinned iOS release ZIP")
            names.add(name.casefold())
            destination = root.joinpath(*parts)
            if member.is_dir():
                destination.mkdir(parents=True, exist_ok=True)
            else:
                destination.parent.mkdir(parents=True, exist_ok=True)
                with archive.open(member) as source, destination.open("xb") as output:
                    shutil.copyfileobj(source, output)
                destination.chmod(0o755 if mode & 0o111 else 0o644)


def validate_slices(root):
    framework = root / "NodeMobile.xcframework"
    with (framework / "Info.plist").open("rb") as info:
        libraries = plistlib.load(info)["AvailableLibraries"]
    if len(libraries) != len(SLICES) or {item["LibraryIdentifier"] for item in libraries} != SLICES.keys():
        raise ValueError("The XCFramework lacks one of its two expected arm64 slices")
    receipt = []
    for item in libraries:
        identifier = item["LibraryIdentifier"]
        platform, expected_sha = SLICES[identifier]
        if (item.get("LibraryPath") != "NodeMobile.framework" or item.get("BinaryPath") != "NodeMobile.framework/NodeMobile" or
                item.get("SupportedArchitectures") != ["arm64"] or item.get("SupportedPlatform") != "ios" or
                item.get("SupportedPlatformVariant") != ("simulator" if platform == "IOSSIMULATOR" else None)):
            raise ValueError(f"Unexpected XCFramework metadata for {identifier}")
        bundle = framework / identifier / "NodeMobile.framework"
        executable = bundle / "NodeMobile"
        with executable.open("rb") as binary:
            if hashlib.file_digest(binary, "sha256").hexdigest() != expected_sha:
                raise ValueError(f"The {identifier} binary digest did not match")
        arch = subprocess.check_output(["xcrun", "lipo", "-archs", executable], text=True).strip()
        build = subprocess.check_output(["xcrun", "vtool", "-show-build", executable], text=True)
        fields = dict(re.findall(r"^\s*(platform|minos|sdk)\s+(\S+)", build, flags=re.MULTILINE))
        if arch != "arm64" or fields != {"platform": platform, "minos": "14.0", "sdk": "26.5"}:
            raise ValueError(f"The {identifier} Mach-O build metadata did not match the locked release")
        install_name = subprocess.check_output(["xcrun", "otool", "-D", executable], text=True).splitlines()[-1]
        if install_name != "@rpath/NodeMobile.framework/NodeMobile":
            raise ValueError(f"The {identifier} framework has an unexpected install name")
        strict = subprocess.run(["codesign", "--verify", "--strict", bundle], capture_output=True).returncode == 0
        receipt.append({"identifier": identifier, "architecture": arch, "sha256": expected_sha,
                        "strictFrameworkSignatureValid": strict, **fields})
    return receipt


def release_receipt(root):
    return {"profile": f"digidem-{VERSION}", "release": f"v{VERSION}", "sourceCommit": COMMIT,
            "sourceTagObject": TAG_OBJECT, "archiveURL": ARCHIVE_URL, "archiveBytes": ARCHIVE_BYTES,
            "archiveSHA256": ARCHIVE_SHA, "licenseSHA256": LICENSE_SHA, "slices": validate_slices(root)}


def abseil_notice():
    notice = Path(__file__).resolve().parents[1] / "docs/licenses/NodeMobile-Abseil.txt"
    return notice.read_text(encoding="utf-8").replace("24.23.0", "24.20.0")


def verify_staged(output):
    licenses = output / "Licenses"
    license_content = (licenses / "NodeMobile-LICENSE.txt").read_bytes()
    if len(license_content) != LICENSE_BYTES or hashlib.sha256(license_content).hexdigest() != LICENSE_SHA:
        raise ValueError("The staged NodeMobile license does not match the pinned source")
    if (licenses / "NodeMobile-Abseil.txt").read_text(encoding="utf-8") != abseil_notice():
        raise ValueError("The staged NodeMobile Abseil notice does not match the pinned source")
    if json.loads((output / "NodeMobile-release.json").read_text(encoding="utf-8")) != release_receipt(output):
        raise ValueError("The staged NodeMobile receipt does not match the verified release")


def stage(args):
    requested = args.output.expanduser()
    output = requested.resolve()
    if requested.is_symlink() or output.exists():
        raise ValueError("Choose a new output directory for this versioned release")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".digidem-node-ios-", dir=output.parent) as temporary:
        work = Path(temporary)
        archive = work / ASSET
        checked_file(args.archive, ARCHIVE_URL + "?download=1", archive, ARCHIVE_BYTES, ARCHIVE_SHA)
        destination = work / VERSION
        licenses = destination / "Licenses"
        licenses.mkdir(parents=True)
        checked_file(args.license, LICENSE_URL, licenses / "NodeMobile-LICENSE.txt", LICENSE_BYTES, LICENSE_SHA)
        (licenses / "NodeMobile-Abseil.txt").write_text(abseil_notice(), encoding="utf-8")
        extract_release(archive, destination)
        receipt = release_receipt(destination)
        (destination / "NodeMobile-release.json").write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
        destination.rename(output)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version", choices=[VERSION])
    parser.add_argument("output", type=Path)
    parser.add_argument("--archive", type=Path, help="Use a local copy of the pinned full iOS ZIP")
    parser.add_argument("--license", type=Path, help="Use a local copy of LICENSE from the pinned Digidem source commit")
    parser.add_argument("--verify-staged", action="store_true", help="Recheck a staged framework and its notices without modifying them")
    args = parser.parse_args()
    if args.verify_staged and (args.archive or args.license):
        parser.error("--verify-staged cannot be combined with release inputs")
    try:
        if args.verify_staged:
            verify_staged(args.output.expanduser())
        else:
            stage(args)
    except (OSError, ValueError, RuntimeError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Could not stage Digidem iOS NodeMobile: {error}\n")
    print(f"Verified NodeMobile {args.version} staged at {args.output}")


if __name__ == "__main__":
    main()
