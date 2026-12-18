from collections import Counter
import json
from pathlib import Path
import sys
import wcwidth


def main():
    if sys.argv[1:] == ["bounded-output"]:
        print("字" * 30000)
        print("检" * 30000, file=sys.stderr)
        return 7
    if sys.argv[1:] == ["deadline"]:
        while True:
            pass

    text = sys.stdin.read()
    print(json.dumps({
        "implementation": sys.implementation.name,
        "version": ".".join(str(part) for part in sys.version_info[:3]),
        "platform": sys.platform,
        "isolated": sys.flags.isolated == 1,
        "userSiteDisabled": sys.flags.no_user_site == 1,
        "bytecodeDisabled": sys.dont_write_bytecode,
        "characterCounts": dict(Counter(text)),
        "terminalWidth": wcwidth.wcswidth(text),
        "wheelVersion": wcwidth.__version__,
        "bundledWheelLoaded": Path(wcwidth.__file__).is_relative_to(Path(__file__).parents[1] / "packages"),
    }, ensure_ascii=False))
    print("python fixture stderr", file=sys.stderr)
    return 0
