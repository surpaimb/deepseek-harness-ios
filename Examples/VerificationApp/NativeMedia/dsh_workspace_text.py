"""Summarize one selected text document without sending its text to the model."""
import json
import sys
from wcwidth import wcswidth


def main():
    operation = sys.argv[1]
    source = sys.stdin.read()
    if operation == "textStats":
        lines = source.splitlines()
        summary = {
            "bytes": len(source.encode("utf-8")),
            "codePoints": len(source),
            "lines": len(lines),
            "words": len(source.split()),
            "maxLineDisplayColumns": max((wcswidth(line) for line in lines), default=0),
        }
    elif operation == "jsonSummary":
        try:
            value = json.loads(source.lstrip("\ufeff"))
        except (ValueError, RecursionError):
            print("The selected file does not contain supported JSON.", file=sys.stderr)
            return 2
        shapes = {dict: "object", list: "array", str: "string", bool: "boolean",
                  int: "number", float: "number", type(None): "null"}
        summary = {"type": shapes[type(value)]}
        if isinstance(value, (dict, list)):
            summary["entries"] = len(value)
    else:
        return 2

    print(json.dumps({"engine": "CPython", "version": ".".join(map(str, sys.version_info[:3])),
                      "summary": summary}, sort_keys=True))
    return 0
