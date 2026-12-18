"""The application-bundled host for fixed, trusted Python modules."""
from contextlib import redirect_stderr, redirect_stdout
from importlib.util import module_from_spec, spec_from_file_location
import io
import json
import sys


class CapturedText:
    encoding = "utf-8"

    def __init__(self, limit=8192):
        self.remaining = limit
        self.storage = io.StringIO()
        self.truncated = False

    def write(self, text):
        prefix = text[: self.remaining]
        encoded = prefix.encode("utf-8", errors="replace")
        self.truncated |= len(prefix) != len(text) or len(encoded) > self.remaining
        accepted = encoded[: self.remaining].decode("utf-8", errors="ignore")
        self.storage.write(accepted)
        self.remaining = 0 if self.truncated else self.remaining - len(accepted.encode("utf-8"))
        return len(text)

    def flush(self):
        pass


def run(module_file, input_text, arguments):
    stdout, stderr = CapturedText(), CapturedText()
    saved_input, saved_args = sys.stdin, sys.argv
    entry_name = "_dsh_bundled_entry"
    status = "exited"
    try:
        sys.stdin = io.StringIO(input_text)
        sys.argv = [module_file, *arguments]
        with redirect_stdout(stdout), redirect_stderr(stderr):
            spec = spec_from_file_location(entry_name, module_file)
            module = module_from_spec(spec)
            sys.modules[entry_name] = module
            spec.loader.exec_module(module)
            exit_code = module.main()
            if exit_code is None:
                exit_code = 0
            if type(exit_code) is not int or not 0 <= exit_code <= 255:
                raise ValueError("The module must return a status from 0 through 255")
    except Exception as error:
        stderr.write(f"Python error: {type(error).__name__}\n")
        status = "failed"
        exit_code = None
    finally:
        sys.stdin, sys.argv = saved_input, saved_args
        sys.modules.pop(entry_name, None)

    return json.dumps({
        "status": status,
        "exitCode": exit_code,
        "stdout": stdout.storage.getvalue(),
        "stderr": stderr.storage.getvalue(),
        "stdoutTruncated": stdout.truncated,
        "stderrTruncated": stderr.truncated,
    }, ensure_ascii=False)
