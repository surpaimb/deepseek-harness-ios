"""Write synthetic DeepSeek export archives used by the distribution smoke."""
import json
from pathlib import Path
import struct
import sys
import zipfile
import zlib


STAMP = "2026-01-01T00:00:00Z"
QUESTION = "Which synthetic city did we save?"
ANSWER = "The selected city is Amber Bay."
ALTERNATIVE = "The alternate city is Cedar Hill."
CONVERSATION = "distribution-history"


def fragment(kind, text):
    return {"type": kind, "content": text}


def message(id, parent, role, fragments):
    return {"id": id, "parent_id": parent, "role": role, "status": "FINISHED",
            "inserted_at": STAMP, "fragments": fragments}


def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def pixel_image():
    header = struct.pack(">IIBBBBB", 1, 1, 8, 6, 0, 0, 0)
    scanline = bytes([0, 24, 86, 150, 255])
    return (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", header) +
            png_chunk(b"IDAT", zlib.compress(scanline)) + png_chunk(b"IEND", b""))


def conversation(id, file=None):
    fragments = [fragment("REQUEST", QUESTION)]
    if file:
        fragments.append({"type": "FILE", "files": [file]})
    return {"id": id, "title": "Saved city", "inserted_at": STAMP, "current_message_id": 2,
            "messages": [message(1, None, "USER", fragments),
                         message(2, 1, "ASSISTANT", [fragment("RESPONSE", ANSWER)]),
                         message(9, 1, "ASSISTANT", [fragment("RESPONSE", ALTERNATIVE)])]}


def pack(path, conversations, attachments=None):
    with zipfile.ZipFile(path, "w") as archive:
        def write(name, data):
            entry = zipfile.ZipInfo(name)
            archive.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)
        write("manifest.json", json.dumps({"export_format_version": 3}))
        write("chat_session_index.json", json.dumps([{"id": c["id"]} for c in conversations]))
        for chat in conversations:
            write(f"chat_sessions/{chat['id']}.json", json.dumps(chat))
        for name, image in (attachments or {}).items():
            write(name, image)


def main(directory):
    image = pixel_image()
    path = f"chat_sessions/{CONVERSATION}_files/city.png"
    attachment = {"id": "synthetic-image", "file_name": "city.png", "file_size": len(image),
                  "is_image": True, "export_path": path}
    pack(directory / "HistoryV3.zip", [conversation(CONVERSATION, attachment)], {path: image})

    cyclic = conversation("distribution-cyclic")
    cyclic["messages"][0]["parent_id"] = 2
    pack(directory / "HistoryRejected.zip", [conversation("distribution-must-not-publish"), cyclic])

    legacy = {"id": "distribution-legacy", "title": "Earlier export", "inserted_at": STAMP,
              "mapping": {"root": {"id": "root", "parent": None, "message": None},
                          "1": {"id": "1", "parent": "root",
                                "message": {"inserted_at": STAMP, "fragments": [
                                    fragment("REQUEST", "Which synthetic number did we save?"),
                                    fragment("RESPONSE", "The synthetic number is 407.")]}}}}
    (directory / "HistoryLegacy.json").write_text(json.dumps([legacy]), encoding="utf-8")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
