"""Write reproducible pure-Python wheels for the simulator package tests."""

from pathlib import Path
import sys
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo


def make_wheel(folder, version, dependency=None):
    directory = f"dsh_wheel_fixture-{version}.dist-info"
    files = {
        "dsh_wheel_fixture/__init__.py": (
            "import sys\n"
            "if sys.platform != 'emscripten':\n    raise RuntimeError('Expected isolated workspace Python')\n"
            f"def label():\n    return 'local wheel {version}'\n"
        ),
        f"{directory}/WHEEL": "Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
        f"{directory}/METADATA": (
            "Metadata-Version: 2.4\nName: dsh-wheel-fixture\n"
            f"Version: {version}\nLicense-Expression: MIT\nRequires-Python: >=3.11\n"
        ),
    }
    if dependency:
        files[f"{directory}/METADATA"] += f"Requires-Dist: {dependency}\n"
    record = f"{directory}/RECORD"
    files[record] = "".join(f"{name},,\n" for name in (*files, record))
    with ZipFile(folder / f"dsh_wheel_fixture-{version}-py3-none-any.whl", "w") as wheel:
        for name, content in files.items():
            wheel.writestr(ZipInfo(name), content, compress_type=ZIP_DEFLATED)


if __name__ == "__main__":
    folder = Path(sys.argv[1])
    folder.mkdir()
    make_wheel(folder, "1.0")
    make_wheel(folder, "2.0")
    make_wheel(folder, "3.0", "dsh-test-missing-package==1.0")
