#!/usr/bin/env python3
"""Extract the pinned KaTeX browser scripts and WOFF2 fonts from an npm tarball."""

import argparse
import base64
import hashlib
import re
import tarfile
from pathlib import Path


VERSION = "0.18.7"
INTEGRITY = "h+UCwkZ+4Jz8WQ7MLGfj7UVFrRCizGb912fwF4luGdYsC5paYG1vx+jy+KRcC/XkpjGva/P7nAWuxNnPzRvzHw=="


def read_asset(archive, name):
    member = archive.getmember(name)
    if not member.isfile():
        raise ValueError(f"KaTeX asset is not a regular file: {name}")
    with archive.extractfile(member) as source:
        return source.read()


def stage(source, destination):
    with source.open("rb") as package:
        digest = hashlib.file_digest(package, "sha512").digest()
        if digest != base64.b64decode(INTEGRITY):
            raise ValueError(f"KaTeX {VERSION} archive integrity mismatch")
        package.seek(0)
        with tarfile.open(fileobj=package, mode="r:gz") as archive:
            assets = {
                "LICENSE": read_asset(archive, "package/LICENSE"),
                "katex.min.js": read_asset(archive, "package/dist/katex.min.js"),
                "auto-render.min.js": read_asset(archive, "package/dist/contrib/auto-render.min.js"),
            }
            css = read_asset(archive, "package/dist/katex.min.css")
            css = re.sub(rb',url\(fonts/KaTeX_[A-Za-z0-9-]+\.(?:woff|ttf)\) format\("(?:woff|truetype)"\)', b"", css)
            fonts = set(re.findall(rb"url\((fonts/KaTeX_[A-Za-z0-9-]+\.woff2)\)", css))
            if not fonts or set(re.findall(rb"url\(([^)]+)\)", css)) != fonts:
                raise ValueError("KaTeX CSS has unexpected font or resource references")
            assets["katex.min.css"] = css
            for font in sorted(fonts):
                name = font.decode("ascii")
                assets[name] = read_asset(archive, f"package/dist/{name}")

    destination.mkdir(parents=True)
    (destination / "fonts").mkdir()
    for name, data in assets.items():
        (destination / name).write_bytes(data)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("output", type=Path)
    arguments = parser.parse_args()
    stage(arguments.archive, arguments.output)
