#!/usr/bin/env python3
"""Extract the two pinned, licensed browser effect modules without running npm code."""

import argparse
import base64
import hashlib
from pathlib import Path
import re
import tarfile


PACKAGES = (
    ('ai-motion', '0.4.8', 'Motion', 'package/build/Motion.js',
     '9nQVjf8lrYQWSW0sZdb9bES4x8Ei1w9C0S62po2KvRbMjslmjm0WMeszyW771SEauDnu4YGWqurLZ/gCkCTosQ=='),
    ('page-agent-ui', '1.12.4', 'I18n, Panel', 'package/dist/lib/page-agent-ui.js',
     'ucjN8l2PB6uBhZEHFc4AunMDLxl4ZRcsLTlSaV7QsxFOnxR6/2V6kHeTJ+YhaY/GmoRs2CzA6Sxghe/YkBXjgQ=='),
)


def extract(archives: Path, destination: Path) -> None:
    destination.mkdir(parents=True, exist_ok=True)
    notices = []
    for package, version, exports, source, digest in PACKAGES:
        archive = archives / f'{package}-{version}.tgz'
        if base64.b64encode(hashlib.sha512(archive.read_bytes()).digest()).decode() != digest:
            raise SystemExit(f'Unexpected archive digest for {package} {version}.')
        with tarfile.open(archive, 'r:gz') as upstream:
            javascript = upstream.extractfile(source).read().decode('utf-8')
            license_text = upstream.extractfile('package/LICENSE').read()
        javascript = re.sub(r'\n//# sourceMappingURL=.*\s*$', '', javascript)
        variable = 'BrowserMotion' if package == 'ai-motion' else 'BrowserPanel'
        encoded, count = re.subn(r'\bexport\s*\{([\s\S]*?)\};?\s*$',
                                 f'globalThis.{variable} = {{ {exports} }};', javascript)
        if count != 1 or re.search(r'^\s*import\b', encoded, flags=re.MULTILINE):
            raise SystemExit(f'Unexpected module shape for {package} {version}.')
        (destination / f'{package}.js').write_text(f'(() => {{\n{encoded}\n}})();\n', encoding='utf-8')
        (destination / f'{package}-LICENSE.txt').write_bytes(license_text)
        notices.append(f'{package} {version} | MIT | sha512-{digest}')
    (destination / 'Sources.txt').write_text('\n'.join(notices) + '\n', encoding='utf-8')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('archives', type=Path)
    parser.add_argument('destination', type=Path)
    options = parser.parse_args()
    extract(options.archives, options.destination)
