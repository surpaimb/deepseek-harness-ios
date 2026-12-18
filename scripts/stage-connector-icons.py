#!/usr/bin/env python3
"""Extract selected Simple Icons into a local Xcode asset catalog."""

import argparse
import base64
import hashlib
import json
from pathlib import Path
import tarfile


VERSION = "16.37.0"
INTEGRITY = "8mCJIhpMYOL9g13GW59EiL3sVXJnTEKGCTZFaekl9UQ3Qo0SwVjnLaJ82QiaH8BKBdouEDzrHMXIWh8cBIy48A=="
BRANDS = ("github", "googledrive", "linear", "notion")
INFO = {"author": "xcode", "version": 1}


def read_file(archive, path):
    member = archive.getmember(path)
    if not member.isfile():
        raise ValueError(f"Simple Icons asset is not a regular file: {path}")
    with archive.extractfile(member) as stream:
        return stream.read()


def write_json(path, value):
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8")


def stage(source, output):
    with source.open("rb") as package:
        if hashlib.file_digest(package, "sha512").digest() != base64.b64decode(INTEGRITY):
            raise ValueError(f"Simple Icons {VERSION} archive integrity mismatch")
        package.seek(0)
        with tarfile.open(fileobj=package, mode="r:gz") as archive:
            icons = {name: read_file(archive, f"package/icons/{name}.svg") for name in BRANDS}
            license_bytes = read_file(archive, "package/LICENSE.md")

    output.mkdir(parents=True)
    catalog = output / "BrandAssets.xcassets"
    catalog.mkdir()
    write_json(catalog / "Contents.json", {"info": INFO})
    for brand, svg in icons.items():
        images = catalog / f"connector-{brand}.imageset"
        images.mkdir()
        (images / "Icon.svg").write_bytes(svg)
        write_json(images / "Contents.json", {
            "images": [{"idiom": "universal", "filename": "Icon.svg"}],
            "info": INFO,
            "properties": {"preserves-vector-representation": True},
        })

    notices = output / "Notices"
    notices.mkdir()
    (notices / "SimpleIcons-LICENSE.md").write_bytes(license_bytes)
    write_json(notices / "SimpleIcons.json", {
        "version": VERSION,
        "integrity": "sha512-" + INTEGRITY,
        "source": f"https://registry.npmjs.org/simple-icons/-/simple-icons-{VERSION}.tgz",
        "icons": list(icons),
    })


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    stage(args.archive, args.output)
