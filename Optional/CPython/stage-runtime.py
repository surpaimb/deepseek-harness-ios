#!/usr/bin/env python3
"""Prepare the trusted offline Pyodide publication and bound its WebAssembly memory."""
import json
from pathlib import Path
import shutil
import sys
import tarfile


def read_uleb(data, start):
    value = 0
    for index in range(start, start + 5):
        byte = data[index]
        value |= (byte & 0x7F) << (7 * (index - start))
        if byte < 0x80:
            return value, index + 1
    raise ValueError("Unexpected WebAssembly section length")


def cap_memory(data):
    if not data.startswith(b"\x00asm\x01\x00\x00\x00"):
        raise ValueError("Unexpected WebAssembly format")
    position = 8
    while position < len(data):
        section = data[position]
        length, content = read_uleb(data, position + 1)
        end = content + length
        if section == 5:
            # One non-shared memory. Keep the upstream initial size (480 pages) and replace
            # the pinned 65,536-page maximum with 2,048 pages (128 MiB). Opcodes are unchanged.
            if data[content:end] != bytes.fromhex("01 01 e0 03 80 80 04"):
                raise ValueError("The pinned Pyodide memory declaration changed")
            return data[:position] + bytes.fromhex("05 06 01 01 e0 03 80 10") + data[end:]
        position = end
    raise ValueError("No WebAssembly memory section")


def stage(archive, destination):
    with tarfile.open(archive, "r:gz") as package:
        files = ("pyodide.mjs", "pyodide.asm.mjs", "python_stdlib.zip", "pyodide.asm.wasm", "pyodide-lock.json")
        for name in files:
            with package.extractfile(f"package/{name}") as source:
                target = destination / name
                if name == "pyodide.asm.wasm":
                    target.write_bytes(cap_memory(source.read()))
                elif name == "pyodide-lock.json":
                    lock = json.load(source)
                    if lock["info"]["python"] != "3.14.2":
                        raise ValueError("Unexpected CPython release")
                    target.write_text(json.dumps({"info": lock["info"], "packages": {}}) + "\n", encoding="utf-8")
                else:
                    with target.open("wb") as output:
                        shutil.copyfileobj(source, output)


if __name__ == "__main__":
    stage(Path(sys.argv[1]), Path(sys.argv[2]))
