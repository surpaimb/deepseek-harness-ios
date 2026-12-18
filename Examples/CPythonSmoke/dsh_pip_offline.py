"""Validate and install offline Python wheels through the pinned device pip."""

import base64
from contextlib import redirect_stdout
from email.parser import BytesParser
import hashlib
from io import BytesIO
from importlib import import_module
from importlib.util import module_from_spec, spec_from_file_location
import json
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import tempfile
import unicodedata
import zipfile


BUNDLE = Path(__file__).resolve().parent.parent / "OfflinePip"
WHEEL_LIMIT = 128 * 1024
WORKSPACE_VERSION = "3.14.2"
PACKAGE_NAME = re.compile(r"[a-z][a-z0-9-]{0,31}")
WHEEL_NAME = re.compile(r"[A-Za-z0-9_.-]{1,180}-py\d+(?:\.py\d+)*-none-any\.whl")


class WheelRejected(ValueError):
    """A rejection with a fixed explanation for the package selection interface."""


def forbid_external_execution(event, arguments):
    if event == "ctypes.dlopen":
        raise ImportError("Native libraries cannot be loaded through ctypes in the offline package runner")
    if event.startswith("socket.") or event in (
        "subprocess.Popen", "os.system", "os.fork", "os.forkpty", "os.posix_spawn",
        "os.exec", "os.spawn", "os.chdir",
    ):
        raise PermissionError(f"{event} is unavailable in the offline package runner")


def digest(path):
    with path.open("rb") as file:
        return hashlib.file_digest(file, "sha256").hexdigest()


def inspect_wheel(filename, contents):
    from pip._vendor.packaging.requirements import Requirement
    from pip._vendor.packaging.specifiers import SpecifierSet
    from pip._vendor.packaging.tags import parse_tag
    from pip._vendor.packaging.utils import canonicalize_name, parse_wheel_filename
    from pip._vendor.packaging.version import Version

    if not WHEEL_NAME.fullmatch(filename) or not 1 <= len(contents) <= WHEEL_LIMIT:
        raise WheelRejected("Select a pure-Python wheel of at most 128 KiB.")
    name, version, _, expected_tags = parse_wheel_filename(filename)
    if not PACKAGE_NAME.fullmatch(name):
        raise ValueError("Invalid Python package name")
    wheel_name, wheel_version, *_ = filename.split("-")
    info_directory = f"{wheel_name}-{wheel_version}.dist-info"
    with zipfile.ZipFile(BytesIO(contents)) as archive:
        members = archive.infolist()
        if len(members) > 512 or sum(member.file_size for member in members) > 4 * 1024 * 1024:
            raise WheelRejected("The wheel expands beyond the size limit.")
        paths = set()
        for member in members:
            path = member.filename.removesuffix("/")
            normalized = unicodedata.normalize("NFD", path.casefold())
            components = path.split("/")
            mode = stat.S_IFMT(member.external_attr >> 16)
            if (
                normalized in paths or member.orig_filename != member.filename or
                any(part in ("", ".", "..") or part.startswith(".") or
                    part.endswith((" ", ".")) or part.casefold() == "__pycache__" or
                    part.casefold().endswith((".data", ".framework", ".bundle")) for part in components) or
                any(character in path for character in "\\:") or any(ord(character) < 32 for character in path) or
                mode not in (0, stat.S_IFDIR if member.is_dir() else stat.S_IFREG) or
                bool(member.flag_bits & 1) or
                (components[0].casefold().endswith(".dist-info") and components[0] != info_directory) or
                path.casefold().endswith((".pth", ".pyc", ".so", ".dylib", ".dll", ".pyd", ".exe", ".a", ".o"))
            ):
                raise WheelRejected("The wheel contains unsupported or duplicate archive members.")
            paths.add(normalized)
        metadata = BytesParser().parsebytes(archive.read(f"{info_directory}/METADATA"), headersonly=True)
        wheel = BytesParser().parsebytes(archive.read(f"{info_directory}/WHEEL"), headersonly=True)
        if f"{info_directory}/record".casefold() not in paths:
            raise ValueError("The wheel has no installation record")
        if (
            len(metadata.get_all("Name", [])) != 1 or canonicalize_name(metadata["Name"]) != name or
            len(metadata.get_all("Version", [])) != 1 or Version(metadata["Version"]) != version or
            wheel.get_all("Root-Is-Purelib", []) != ["true"] or
            {tag for value in wheel.get_all("Tag", []) for tag in parse_tag(value)} != expected_tags
        ):
            raise WheelRejected("The wheel metadata does not match its filename.")
        if not SpecifierSet(metadata.get("Requires-Python", "")).contains(WORKSPACE_VERSION):
            raise WheelRejected("The wheel does not support the workspace Python version.")
        for dependency in metadata.get_all("Requires-Dist", []):
            requirement = Requirement(dependency)
            workspace = {"extra": "", "python_version": "3.14", "python_full_version": WORKSPACE_VERSION,
                         "platform_system": "Emscripten", "sys_platform": "emscripten", "os_name": "posix",
                         "platform_machine": "wasm32", "implementation_version": WORKSPACE_VERSION}
            if requirement.marker is None or requirement.marker.evaluate({"extra": ""}) or requirement.marker.evaluate(workspace):
                raise WheelRejected("Select a self-contained wheel without required dependencies.")
        license_name = " ".join(metadata.get("License-Expression", metadata.get("License", "")).split())
    bounded_license = license_name.encode("utf-8")[:120].decode("utf-8", errors="ignore")
    return {"name": name, "version": str(version), "license": bounded_license or "Unspecified",
            "wheel": filename, "sha256": hashlib.sha256(contents).hexdigest(), "imported": True}


def local_wheel(directory):
    if directory.is_symlink() or directory.resolve() != directory:
        raise ValueError("The local wheel directory is unavailable")
    source = directory / "source"
    if source.is_symlink() or not source.is_dir():
        raise ValueError("The local wheel copy is unavailable")
    paths = list(source.iterdir())
    if len(paths) != 1:
        raise ValueError("The local wheel copy is unavailable")
    wheel = paths[0]
    metadata = directory / "Lock.json"
    if (
        not wheel.is_file() or wheel.is_symlink() or not 1 <= wheel.stat().st_size <= WHEEL_LIMIT or
        metadata.is_symlink() or not metadata.is_file() or not 1 <= metadata.stat().st_size <= 1024
    ):
        raise ValueError("The local wheel copy is unavailable")
    saved = json.loads(metadata.read_bytes())
    package = inspect_wheel(wheel.name, wheel.read_bytes())
    if saved != package or directory.name != package["name"]:
        raise ValueError("Local Python wheel digest or identity mismatch")
    return package, wheel


def verify_install(destination, wheel):
    if destination.is_symlink() or not destination.is_dir():
        raise ValueError("The offline installation is unavailable")
    with zipfile.ZipFile(wheel) as archive:
        expected = set()
        generated_metadata = set()
        for member in archive.infolist():
            path = destination / member.filename
            expected.add(path)
            expected.update(parent for parent in path.parents if destination in parent.parents)
            if member.is_dir():
                continue
            info = path.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or path.resolve() != path:
                raise ValueError("An installed file did not match the reviewed wheel")
            if member.filename.endswith(".dist-info/RECORD"):
                generated_metadata.update(path.parent / name for name in ("INSTALLER", "REQUESTED", "direct_url.json"))
            elif info.st_size != member.file_size or digest(path) != hashlib.sha256(archive.read(member)).hexdigest():
                raise ValueError("An installed file did not match the reviewed wheel")
        actual = set(destination.rglob("*"))
        if actual - expected - generated_metadata or any(path.is_symlink() for path in actual):
            raise ValueError("The installed package has unexpected files")


def install(destination, wheel, package, pip_version):
    if destination.exists() or destination.is_symlink():
        verify_install(destination, wheel)
        return
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".installing-", dir=destination.parent) as temporary:
        scratch = Path(temporary)
        requirements = scratch / "requirements.txt"
        requirements.write_text(f"{package['name']} @ {wheel.as_uri()} --hash=sha256:{package['sha256']}\n", encoding="utf-8")
        staged = scratch / "packages"
        scratch_temp = scratch / "tmp"
        scratch_temp.mkdir(mode=0o700)
        previous_temp, previous_environment, previous_umask = tempfile.tempdir, os.environ, os.umask
        tempfile.tempdir = str(scratch_temp)
        # pip's umask helper uses set/restore to read the process mask. Provide a private-mode
        # value without changing process-wide state shared with embedded Node and the host.
        os.umask = lambda _mode: 0o077
        # Replace the Python mapping only. The embedded Node and iOS host keep their process environment.
        os.environ = {"PIP_CONFIG_FILE": os.devnull, "HOME": str(scratch)}
        try:
            import pip
            from pip._internal.cli.main import main as pip_main

            if pip.__version__ != pip_version:
                raise ValueError("The packaged pip version does not match the device lock")
            try:
                import_module("pip._internal.operations.install.wheel")
            except ImportError as error:
                print(f"The bundled pip wheel installer cannot load: {error}", file=sys.stderr)
                raise
            with redirect_stdout(sys.stderr):
                result = pip_main([
                    "--isolated", "--disable-pip-version-check", "--no-input", "--quiet",
                    "--use-deprecated=legacy-certs",
                    "install", "--no-index", "--no-deps", "--no-cache-dir", "--no-compile",
                    "--only-binary=:all:", "--require-hashes", "--platform", "any",
                    "--target", str(staged), "-r", str(requirements),
                ])
        finally:
            tempfile.tempdir, os.environ, os.umask = previous_temp, previous_environment, previous_umask
        if result != 0:
            raise RuntimeError(f"The bundled pip returned {result}")
        verify_install(staged, wheel)
        staged.rename(destination)


def encode_domain(destination, wheel, domain):
    verify_install(destination, wheel)
    package_directory = destination / "idna"
    spec = spec_from_file_location("idna", package_directory / "__init__.py",
                                   submodule_search_locations=[str(package_directory)])
    module = module_from_spec(spec)
    sys.modules["idna"] = module
    spec.loader.exec_module(module)
    try:
        return module.encode(domain, uts46=True).decode("ascii")
    except module.IDNAError:
        return None


def manage():
    action, root_text, name = sys.argv[1:]
    root = Path(root_text)
    if root.resolve() != root:
        raise ValueError("The account package directory is unavailable")
    sys.addaudithook(forbid_external_execution)
    lock = json.loads((BUNDLE / "Lock.json").read_text(encoding="utf-8"))
    packages = {package["name"]: package for package in lock["packages"]}
    if len(packages) != len(lock["packages"]) or not 1 <= len(packages) <= 8 or "idna" not in packages:
        raise ValueError("Unsupported offline Python package")
    local_root = root / "local-wheels"
    if local_root.resolve() != local_root:
        raise ValueError("The account package directory is unavailable")
    local = {}
    if local_root.is_dir():
        for directory in sorted(local_root.iterdir()):
            if PACKAGE_NAME.fullmatch(directory.name):
                key = directory.name
                if key in packages:
                    raise ValueError("A local wheel conflicts with an application package")
                try:
                    item, original = local_wheel(directory)
                    verified = (directory / "install").is_dir()
                except (OSError, ValueError, KeyError, TypeError, zipfile.BadZipFile):
                    # Keep the bounded directory name visible so users can remove the damaged copy.
                    item = {"name": key, "version": "", "license": "", "imported": True}
                    original, verified = None, False
                local[key] = (item, original, verified)

    def files(package):
        key = package["name"]
        if key in local:
            return local_root / key / "install", local[key][1]
        filename = package["wheel"]
        if not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", key) or not WHEEL_NAME.fullmatch(filename):
            raise ValueError("Invalid reviewed Python package")
        destination = root / "packages" if key == "idna" else root / "dependencies" / key
        if destination.resolve() != destination:
            raise ValueError("The account package directory is unavailable")
        return destination, BUNDLE / "wheels" / filename

    def checked_wheel(package, wheel):
        if wheel is None or not wheel.is_file() or wheel.is_symlink() or digest(wheel) != package["sha256"]:
            raise ValueError("Offline Python wheel digest mismatch")
        return wheel

    def summary(package):
        destination, _ = files(package)
        key = package["name"]
        imported = key in local
        verified = not imported or local[key][2]
        return {**{key: package[key] for key in ("name", "version", "license")},
                "installed": imported or destination.is_dir(), "imported": imported, "verified": verified}

    reviewed = None
    if action in ("inspect-wheel", "install-wheel"):
        request = json.loads(sys.stdin.read())
        contents = base64.b64decode(request["contents"], validate=True)
        reviewed = inspect_wheel(request["filename"], contents)
        key = reviewed["name"]
        if request["sha256"] != reviewed["sha256"] or key in packages:
            raise WheelRejected("The reviewed wheel changed or conflicts with a bundled package.")
        if action == "install-wheel":
            if key in local:
                if local[key][0] != reviewed:
                    raise WheelRejected("Remove the existing copy before installing a different wheel.")
                destination, filename = files(reviewed)
                verify_install(destination, checked_wheel(reviewed, filename))
            else:
                all_packages = list(packages.values()) + [entry[0] for entry in local.values()]
                installed_bytes = sum(wheel.stat().st_size for destination, wheel in map(files, all_packages)
                                      if destination.is_dir() and wheel is not None)
                # Reserve space in the worker for all packaged wheels, even if they are installed later.
                reserved_bytes = sum(wheel.stat().st_size for destination, wheel in map(files, packages.values())
                                     if not destination.is_dir())
                if len(packages) + len(local) >= 8 or installed_bytes + reserved_bytes + len(contents) > 512 * 1024:
                    raise WheelRejected("The workspace package limit would be exceeded.")
                local_root.mkdir(mode=0o700, parents=True, exist_ok=True)
                with tempfile.TemporaryDirectory(prefix=".installing-", dir=local_root) as temporary:
                    staged = Path(temporary) / key
                    source = staged / "source"
                    source.mkdir(mode=0o700, parents=True)
                    original = source / reviewed["wheel"]
                    original.write_bytes(contents)
                    install(staged / "install", original, reviewed, lock["pip"]["version"])
                    (staged / "Lock.json").write_text(json.dumps(reviewed), encoding="utf-8")
                    destination = local_root / key
                    staged.rename(destination)
                    local[key] = (reviewed, destination / "source" / reviewed["wheel"], True)
            name = key

    combined = {**packages, **{key: item[0] for key, item in local.items()}}
    if name not in combined:
        raise ValueError("Unsupported offline Python package")
    package = combined[name]
    destination, wheel = files(package)
    if action == "install":
        if name in local:
            raise ValueError("Select the original wheel when confirming a local installation")
        install(destination, checked_wheel(package, wheel), package, lock["pip"]["version"])
    elif action == "remove":
        if name in local:
            # Hide the entry atomically so an interrupted deletion never leaves a partial package visible.
            with tempfile.TemporaryDirectory(prefix=".removing-", dir=local_root) as temporary:
                (local_root / name).rename(Path(temporary) / name)
            del combined[name]
        elif destination.exists():
            shutil.rmtree(destination)
    elif action not in ("catalog", "encode", "inspect-wheel", "install-wheel", "workspace-wheel", "workspace-wheels"):
        raise ValueError("Unsupported offline Python package operation")

    response = summary(package)
    if action == "remove":
        response["installed"] = False
    response["available"] = True
    response["pipVersion"] = lock["pip"]["version"]
    response["pythonVersion"] = sys.version.split()[0]
    response["entries"] = [summary(item) for item in combined.values()]
    if reviewed is not None:
        response["reviewedWheel"] = {key: reviewed[key] for key in ("name", "version", "license", "sha256")}
    if action == "catalog":
        for item in packages.values():
            checked_wheel(item, files(item)[1])
    if action in ("workspace-wheel", "workspace-wheels"):
        selected = [package] if action == "workspace-wheel" else combined.values()
        response["workspaceWheels"] = []
        for item in selected:
            installed_path, filename = files(item)
            if item["name"] in local or installed_path.is_dir():
                verify_install(installed_path, checked_wheel(item, filename))
                response["workspaceWheels"].append({key: item[key] for key in ("name", "wheel", "sha256")})
    if action == "encode":
        if name != "idna":
            raise ValueError("IDNA conversion requires the IDNA package")
        input_text = sys.stdin.read().strip()
        if not 1 <= len(input_text.encode("utf-8")) <= 1024 or not response["installed"]:
            response["error"] = "Install the package and provide one bounded domain name."
        else:
            encoded = encode_domain(destination, checked_wheel(package, wheel), input_text)
            if encoded is None:
                response["error"] = "The name is invalid under IDNA rules."
            else:
                response["domain"] = encoded
    print(json.dumps(response, ensure_ascii=False))
    return 0


def main():
    try:
        return manage()
    except WheelRejected as error:
        if sys.argv[1] not in ("inspect-wheel", "install-wheel"):
            raise
        print(json.dumps({"available": True, "installed": False, "entries": [], "error": str(error)}))
        return 0
